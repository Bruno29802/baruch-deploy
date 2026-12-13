#!/usr/bin/env bash
# Deploy manual da FIPE real da Baruch Marketplace, direto na VPS, sem GitHub/GHCR.
#
# O que ele faz, em ordem:
#   1. Baixa o codigo-fonte (tar.gz), confere o SHA-256 e extrai.
#   2. Compila as imagens (app + migrator) na propria VPS, com os labels OCI
#      que a operacao exige (source + revision).
#   3. Publica as imagens num registro local temporario que responde como
#      ghcr.io so durante este script, para as imagens receberem referencia
#      imutavel ghcr.io/dlr-1337/...@sha256:<digest>. Isso mantem backup,
#      rollback e deploys futuros funcionando sem alterar nenhuma validacao.
#      O registro, o /etc/hosts e o certificado temporarios sao removidos
#      ao final, mesmo em caso de erro.
#   4. Segue a mesma sequencia do deploy oficial (ops/deploy.sh), usando a
#      biblioteca operacional instalada em /opt/baruch/bin/lib.sh:
#      lock, backup pre-migration (quiesce do slot atual), migration,
#      slot candidato (blue/green), healthcheck + smoke, troca do upstream
#      do Caddy, smoke publico, registro da release e estado.
#   5. Se qualquer etapa falhar, restaura upstream/estado e retoma o slot
#      anterior. O site atual nao e trocado antes do candidato estar saudavel.
#
# Uso:
#   sudo bash deploy-fipe.sh            # implanta a FIPE real
#   sudo bash deploy-fipe.sh rollback   # volta para a release anterior
#
# Antes de usar, troque FONTE_URL pela URL publica do baruch-fonte-fipe.tar.gz.

set -Eeuo pipefail

# ---------------------------------------------------------------------------
# Configuracao (trocar apenas a URL)
# ---------------------------------------------------------------------------
FONTE_URL="https://files.catbox.moe/y9dyub.gz"
FONTE_SHA256="6daec27f2b2707fe1f566544281ad3764e2fc88ea2e6122e4fd83674012f5e37"
# Release sintetica: primeiros 40 hex do SHA-256 do pacote de fonte.
FIPE_RELEASE_SHA="6daec27f2b2707fe1f566544281ad3764e2fc88e"
FIPE_APP_TAG="ghcr.io/dlr-1337/marketplace-automotivo-app:fipe-${FIPE_RELEASE_SHA}"
FIPE_MIGRATOR_TAG="ghcr.io/dlr-1337/marketplace-automotivo-migrator:fipe-${FIPE_RELEASE_SHA}"
FIPE_WORK_ROOT="/opt/baruch/manual-fipe"
FIPE_MANUAL_STATE="/opt/baruch/state/manual-fipe-deploy.env"
FIPE_REGISTRY_CONTAINER="baruch-fipe-registry"
FIPE_REGISTRY_IP="127.0.0.2"

log() { printf '[deploy-fipe] %s\n' "$*" >&2; }
die() { printf '[deploy-fipe] ERRO: %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Privilegios e pre-condicoes basicas
# ---------------------------------------------------------------------------
if [[ $(id -u) -ne 0 ]]; then
  if sudo -n true 2>/dev/null; then
    exec sudo bash "$0" "$@"
  fi
  die "execute como root ou com sudo: sudo bash $0 ${1:-}"
fi

for cmd in docker curl openssl flock tar sha256sum df awk sed grep; do
  command -v "$cmd" >/dev/null 2>&1 || die "comando necessario nao encontrado: $cmd"
done
docker info >/dev/null 2>&1 || die "Docker nao esta acessivel"
docker compose version >/dev/null 2>&1 || die "plugin docker compose nao encontrado"

[[ -f /opt/baruch/bin/lib.sh ]] || die "/opt/baruch/bin/lib.sh nao encontrado; esta VPS nao parece ser a da Baruch"
[[ -f /opt/baruch/compose.production.yml ]] || die "/opt/baruch/compose.production.yml nao encontrado"
[[ -f /etc/baruch/app.env ]] || die "/etc/baruch/app.env nao encontrado"

# Biblioteca operacional oficial (constantes, compose(), smoke, journal, etc.)
# shellcheck source=/dev/null
source /opt/baruch/bin/lib.sh

FIPE_MODE=${1:-deploy}
[[ $FIPE_MODE == deploy || $FIPE_MODE == rollback ]] || die "uso: $0 [deploy|rollback]"

# ---------------------------------------------------------------------------
# Limpeza do registro local temporario (sempre, mesmo em erro)
# ---------------------------------------------------------------------------
FIPE_REGISTRY_DIR=""
FIPE_HOSTS_BACKUP=""
FIPE_CERTS_BACKUP=""
FIPE_CERTS_INSTALLED=0

cleanup_local_registry() {
  if docker container inspect "$FIPE_REGISTRY_CONTAINER" >/dev/null 2>&1; then
    docker rm -f "$FIPE_REGISTRY_CONTAINER" >/dev/null 2>&1 || true
  fi
  if [[ -n $FIPE_HOSTS_BACKUP && -f $FIPE_HOSTS_BACKUP ]]; then
    cat "$FIPE_HOSTS_BACKUP" > /etc/hosts || true
    rm -f -- "$FIPE_HOSTS_BACKUP"
    FIPE_HOSTS_BACKUP=""
  fi
  if [[ $FIPE_CERTS_INSTALLED == 1 ]]; then
    if [[ -n $FIPE_CERTS_BACKUP && -f $FIPE_CERTS_BACKUP ]]; then
      install -o root -g root -m 0644 "$FIPE_CERTS_BACKUP" /etc/docker/certs.d/ghcr.io/ca.crt || true
      rm -f -- "$FIPE_CERTS_BACKUP"
    else
      rm -f -- /etc/docker/certs.d/ghcr.io/ca.crt || true
      rmdir /etc/docker/certs.d/ghcr.io 2>/dev/null || true
    fi
    FIPE_CERTS_INSTALLED=0
    FIPE_CERTS_BACKUP=""
  fi
  if [[ -n $FIPE_REGISTRY_DIR && -d $FIPE_REGISTRY_DIR ]]; then
    rm -rf -- "$FIPE_REGISTRY_DIR"
    FIPE_REGISTRY_DIR=""
  fi
}

# ---------------------------------------------------------------------------
# Rollback manual: volta para a release registrada antes deste deploy
# ---------------------------------------------------------------------------
if [[ $FIPE_MODE == rollback ]]; then
  [[ -f $FIPE_MANUAL_STATE ]] || die "nenhum deploy manual registrado em $FIPE_MANUAL_STATE"
  # shellcheck source=/dev/null
  source "$FIPE_MANUAL_STATE"
  : "${PREVIOUS_SLOT:?}" "${PREVIOUS_RELEASE_SHA:?}" "${PREVIOUS_APP_IMAGE:?}" \
    "${PREVIOUS_MIGRATOR_IMAGE:?}" "${CANDIDATE_SLOT:?}"
  validate_release_sha "$PREVIOUS_RELEASE_SHA"
  validate_app_image_ref "$PREVIOUS_APP_IMAGE"
  validate_migrator_image_ref "$PREVIOUS_MIGRATOR_IMAGE"
  validate_slot "$PREVIOUS_SLOT"
  validate_slot "$CANDIDATE_SLOT"

  log "rollback manual para a release $PREVIOUS_RELEASE_SHA no slot $PREVIOUS_SLOT"
  open_lock_fd "$DEPLOY_LOCK" 9
  flock -w 600 9 || die "tempo esgotado aguardando outro deploy ou rollback"
  [[ ! -e $DEPLOY_JOURNAL_FILE ]] || die "journal de deploy pendente; resolva antes do rollback"

  export RELEASE_SHA=$PREVIOUS_RELEASE_SHA
  export APP_IMAGE=$PREVIOUS_APP_IMAGE
  export MIGRATOR_IMAGE=$PREVIOUS_MIGRATOR_IMAGE
  compose up -d --wait --wait-timeout 120 db
  compose --profile "$PREVIOUS_SLOT" up -d --no-deps "$PREVIOUS_SLOT"
  wait_for_slot "$PREVIOUS_SLOT"
  validate_slot_runtime "$PREVIOUS_SLOT" "$PREVIOUS_APP_IMAGE" "$PREVIOUS_RELEASE_SHA"
  smoke_slot "$PREVIOUS_SLOT"
  activate_upstream "$PREVIOUS_SLOT"
  smoke_proxy
  write_current_release "$PREVIOUS_RELEASE_SHA" "$PREVIOUS_APP_IMAGE" "$PREVIOUS_MIGRATOR_IMAGE" "$PREVIOUS_SLOT"
  write_active_slot "$PREVIOUS_SLOT"
  if [[ $CANDIDATE_SLOT != "$PREVIOUS_SLOT" ]]; then
    stop_slot "$CANDIDATE_SLOT" || log "slot $CANDIDATE_SLOT permaneceu em execucao; pare manualmente se quiser"
  fi
  log "rollback concluido: release $PREVIOUS_RELEASE_SHA ativa no slot $PREVIOUS_SLOT"
  curl --fail --silent --show-error --max-time 10 --output /dev/null https://baruchmarketplace.com/ \
    && log "https://baruchmarketplace.com respondeu OK"
  exit 0
fi

# ---------------------------------------------------------------------------
# Deploy: pre-condicoes e estado atual
# ---------------------------------------------------------------------------
[[ $FONTE_URL != __COLE_AQUI* ]] || die "defina FONTE_URL no topo do script antes de executar"
[[ ! -e $DEPLOY_JOURNAL_FILE ]] || die "journal de deploy pendente em $DEPLOY_JOURNAL_FILE; nao vou mexer ate reconciliar"
[[ -f $ACTIVE_SLOT_FILE && -f $CURRENT_RELEASE_FILE ]] || die "estado atual incompleto (active-slot/current-release.env)"

FIPE_CURRENT_SLOT=$(active_slot)
FIPE_PREVIOUS_SHA=$(current_release_value_or_none RELEASE_SHA)
FIPE_PREVIOUS_APP=$(current_release_value_or_none APP_IMAGE)
FIPE_PREVIOUS_MIGRATOR=$(current_release_value_or_none MIGRATOR_IMAGE)
validate_release_sha "$FIPE_PREVIOUS_SHA"
validate_app_image_ref "$FIPE_PREVIOUS_APP"
validate_migrator_image_ref "$FIPE_PREVIOUS_MIGRATOR"
FIPE_CANDIDATE_SLOT=$(inactive_slot "$FIPE_CURRENT_SLOT")
FIPE_UPSTREAM_SLOT=$(upstream_slot)
[[ $FIPE_UPSTREAM_SLOT == "$FIPE_CURRENT_SLOT" ]] \
  || die "upstream do Caddy ($FIPE_UPSTREAM_SLOT) diverge do slot ativo ($FIPE_CURRENT_SLOT); abortando sem mexer"

if [[ $FIPE_PREVIOUS_SHA == "$FIPE_RELEASE_SHA" ]]; then
  log "a FIPE real ja esta implantada (release $FIPE_RELEASE_SHA no slot $FIPE_CURRENT_SLOT)"
  smoke_proxy
  log "site saudavel; nada a fazer"
  exit 0
fi

# Espaco em disco para build (imagens + cache): exige 15 GB livres.
FIPE_DOCKER_ROOT=$(docker info --format '{{.DockerRootDir}}' 2>/dev/null || printf '/var/lib/docker')
FIPE_FREE_KB=$(df -Pk "$FIPE_DOCKER_ROOT" | awk 'NR==2 {print $4}')
[[ $FIPE_FREE_KB =~ ^[0-9]+$ ]] || die "nao foi possivel medir o espaco livre em $FIPE_DOCKER_ROOT"
(( FIPE_FREE_KB >= 15 * 1024 * 1024 )) \
  || die "espaco livre insuficiente em $FIPE_DOCKER_ROOT ($((FIPE_FREE_KB / 1024 / 1024)) GB; preciso de 15 GB)"

log "release atual: $FIPE_PREVIOUS_SHA (slot $FIPE_CURRENT_SLOT)"
log "nova release FIPE: $FIPE_RELEASE_SHA (slot candidato $FIPE_CANDIDATE_SLOT)"

# Baixa imagens publicas necessarias ANTES de qualquer alteracao de /etc/hosts.
log "baixando imagem do registro local temporario (registry:2)"
docker pull registry:2 >/dev/null

# ---------------------------------------------------------------------------
# Fonte: download, checksum e extracao
# ---------------------------------------------------------------------------
install -d -o root -g root -m 0700 "$FIPE_WORK_ROOT"
FIPE_SRC_DIR="$FIPE_WORK_ROOT/src-$FIPE_RELEASE_SHA"
if [[ -f $FIPE_SRC_DIR/99-baruck-marketplace/package.json ]]; then
  log "fonte ja extraido em $FIPE_SRC_DIR; reaproveitando"
else
  FIPE_TAR="$FIPE_WORK_ROOT/baruch-fonte-fipe.tar.gz"
  log "baixando o codigo-fonte"
  curl --fail --location --silent --show-error --retry 3 --output "$FIPE_TAR" "$FONTE_URL"
  log "conferindo o SHA-256 do pacote"
  printf '%s  %s\n' "$FONTE_SHA256" "$FIPE_TAR" | sha256sum --check --status \
    || die "SHA-256 do fonte nao confere; abortando sem mexer no site"
  rm -rf -- "$FIPE_SRC_DIR"
  install -d -o root -g root -m 0700 "$FIPE_SRC_DIR"
  tar -xzf "$FIPE_TAR" -C "$FIPE_SRC_DIR"
  [[ -f $FIPE_SRC_DIR/99-baruck-marketplace/package.json ]] || die "pacote de fonte inesperado (package.json ausente)"
fi
FIPE_APP_DIR="$FIPE_SRC_DIR/99-baruck-marketplace"

# ---------------------------------------------------------------------------
# Build das imagens na VPS
# ---------------------------------------------------------------------------
log "compilando a imagem da aplicacao (pode levar alguns minutos)"
docker build \
  --target runner \
  --label "org.opencontainers.image.source=$BARUCH_IMAGE_SOURCE_URL" \
  --label "org.opencontainers.image.revision=$FIPE_RELEASE_SHA" \
  --tag "$FIPE_APP_TAG" \
  "$FIPE_APP_DIR"
log "compilando a imagem do migrator"
docker build \
  --target migrator \
  --label "org.opencontainers.image.source=$BARUCH_IMAGE_SOURCE_URL" \
  --label "org.opencontainers.image.revision=$FIPE_RELEASE_SHA" \
  --tag "$FIPE_MIGRATOR_TAG" \
  "$FIPE_APP_DIR"

# ---------------------------------------------------------------------------
# Registro local temporario como ghcr.io para gerar referencias por digest
# ---------------------------------------------------------------------------
trap cleanup_local_registry EXIT
FIPE_REGISTRY_DIR=$(mktemp -d /run/baruch-fipe-registry.XXXXXX)
chmod 0700 "$FIPE_REGISTRY_DIR"
log "preparando registro local temporario"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 \
  -keyout "$FIPE_REGISTRY_DIR/ca.key" -out "$FIPE_REGISTRY_DIR/ca.crt" \
  -subj "/CN=baruch-fipe-local-ca" >/dev/null 2>&1
openssl req -newkey rsa:2048 -nodes \
  -keyout "$FIPE_REGISTRY_DIR/server.key" -out "$FIPE_REGISTRY_DIR/server.csr" \
  -subj "/CN=ghcr.io" >/dev/null 2>&1
printf 'subjectAltName=DNS:ghcr.io\n' > "$FIPE_REGISTRY_DIR/server.ext"
openssl x509 -req -days 2 -in "$FIPE_REGISTRY_DIR/server.csr" \
  -CA "$FIPE_REGISTRY_DIR/ca.crt" -CAkey "$FIPE_REGISTRY_DIR/ca.key" -CAcreateserial \
  -extfile "$FIPE_REGISTRY_DIR/server.ext" -out "$FIPE_REGISTRY_DIR/server.crt" >/dev/null 2>&1
chmod 0644 "$FIPE_REGISTRY_DIR/server.crt" "$FIPE_REGISTRY_DIR/ca.crt"
chmod 0600 "$FIPE_REGISTRY_DIR/server.key"

if [[ -f /etc/docker/certs.d/ghcr.io/ca.crt ]]; then
  FIPE_CERTS_BACKUP=$(mktemp /run/baruch-fipe-certs.XXXXXX)
  cp --preserve=mode,ownership /etc/docker/certs.d/ghcr.io/ca.crt "$FIPE_CERTS_BACKUP"
fi
install -d -o root -g root -m 0755 /etc/docker/certs.d/ghcr.io
install -o root -g root -m 0644 "$FIPE_REGISTRY_DIR/ca.crt" /etc/docker/certs.d/ghcr.io/ca.crt
FIPE_CERTS_INSTALLED=1

FIPE_HOSTS_BACKUP=$(mktemp /run/baruch-fipe-hosts.XXXXXX)
cp --preserve=mode,ownership /etc/hosts "$FIPE_HOSTS_BACKUP"
if ! grep -Eq "^[[:space:]]*${FIPE_REGISTRY_IP//./\\.}[[:space:]]+ghcr\\.io([[:space:]]|$)" /etc/hosts; then
  printf '%s ghcr.io # baruch-fipe-temporario\n' "$FIPE_REGISTRY_IP" >> /etc/hosts
fi

docker rm -f "$FIPE_REGISTRY_CONTAINER" >/dev/null 2>&1 || true
docker run -d \
  --name "$FIPE_REGISTRY_CONTAINER" \
  --restart no \
  --publish "${FIPE_REGISTRY_IP}:443:5000" \
  --volume "$FIPE_REGISTRY_DIR:/certs:ro" \
  --env REGISTRY_HTTP_TLS_CERTIFICATE=/certs/server.crt \
  --env REGISTRY_HTTP_TLS_KEY=/certs/server.key \
  registry:2 >/dev/null

FIPE_REGISTRY_OK=0
for _ in {1..30}; do
  if curl --silent --fail --max-time 3 --cacert "$FIPE_REGISTRY_DIR/ca.crt" \
      --output /dev/null https://ghcr.io/v2/; then
    FIPE_REGISTRY_OK=1
    break
  fi
  sleep 1
done
[[ $FIPE_REGISTRY_OK == 1 ]] || die "registro local temporario nao respondeu; abortando sem mexer no site"

log "publicando as imagens no registro local para gerar os digests"
docker push "$FIPE_APP_TAG" >/dev/null
docker push "$FIPE_MIGRATOR_TAG" >/dev/null

FIPE_APP_IMAGE=$(docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$FIPE_APP_TAG" \
  | grep -E "^ghcr\\.io/dlr-1337/marketplace-automotivo-app@sha256:[0-9a-f]{64}$" | head -n 1 || true)
FIPE_MIGRATOR_IMAGE=$(docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$FIPE_MIGRATOR_TAG" \
  | grep -E "^ghcr\\.io/dlr-1337/marketplace-automotivo-migrator@sha256:[0-9a-f]{64}$" | head -n 1 || true)
[[ -n $FIPE_APP_IMAGE && -n $FIPE_MIGRATOR_IMAGE ]] \
  || die "nao foi possivel obter os digests das imagens; abortando sem mexer no site"

# Garante as imagens locais referenciadas por digest e valida como o deploy oficial.
docker pull "$FIPE_APP_IMAGE" >/dev/null
docker pull "$FIPE_MIGRATOR_IMAGE" >/dev/null
cleanup_local_registry
trap - EXIT
verify_pulled_image "$FIPE_APP_IMAGE" "$FIPE_RELEASE_SHA"
verify_pulled_image "$FIPE_MIGRATOR_IMAGE" "$FIPE_RELEASE_SHA"
log "imagem app: $FIPE_APP_IMAGE"
log "imagem migrator: $FIPE_MIGRATOR_IMAGE"

# ---------------------------------------------------------------------------
# Deploy (mesma sequencia do ops/deploy.sh, sem GitHub/GHCR)
# ---------------------------------------------------------------------------
FIPE_SWITCH_ATTEMPTED=0
FIPE_PREVIOUS_UPSTREAM=""
FIPE_PREVIOUS_STATE=""

on_deploy_failure() {
  local status=$1
  trap - EXIT HUP INT TERM
  set +e
  cleanup_local_registry
  log "deploy falhou (codigo $status); restaurando o slot anterior $FIPE_CURRENT_SLOT"
  local restored=0
  if resume_and_validate_slot "$FIPE_CURRENT_SLOT" "$FIPE_PREVIOUS_APP" "$FIPE_PREVIOUS_SHA"; then
    if [[ $FIPE_SWITCH_ATTEMPTED == 1 && -n $FIPE_PREVIOUS_UPSTREAM ]]; then
      if restore_upstream "$FIPE_PREVIOUS_UPSTREAM" && smoke_proxy; then
        restored=1
      fi
    else
      # Upstream nunca foi trocado; confirma que ele continua no slot anterior.
      if [[ $(upstream_slot 2>/dev/null) == "$FIPE_CURRENT_SLOT" ]] && smoke_proxy; then
        restored=1
      fi
    fi
  fi
  if [[ $restored == 1 ]]; then
    restore_release_state "$FIPE_PREVIOUS_STATE" "$FIPE_CURRENT_SLOT" \
      || log "ATENCAO: nao foi possivel restaurar os arquivos de estado"
    clear_deploy_journal || log "ATENCAO: journal nao pode ser limpo"
    stop_slot "$FIPE_CANDIDATE_SLOT" >/dev/null 2>&1 || true
    remove_failed_candidate_migrator_pin "$FIPE_RELEASE_SHA" "$FIPE_MIGRATOR_IMAGE" \
      || log "ATENCAO: pin do migrator candidato preservado para reconciliacao"
    log "site restaurado na release anterior $FIPE_PREVIOUS_SHA"
  else
    log "ATENCAO: restauracao nao comprovada; journal e slot candidato preservados para reconciliacao manual"
  fi
  rm -f -- "$FIPE_PREVIOUS_UPSTREAM" "$FIPE_PREVIOUS_STATE"
  exit "$status"
}

open_lock_fd "$DEPLOY_LOCK" 9
flock -w 600 9 || die "tempo esgotado aguardando outro deploy ou rollback"

# Revalida o estado depois de adquirir o lock.
[[ ! -e $DEPLOY_JOURNAL_FILE ]] || die "journal de deploy pendente; abortando"
[[ $(active_slot) == "$FIPE_CURRENT_SLOT" ]] || die "slot ativo mudou durante a preparacao; rode o script de novo"
[[ $(current_release_value_or_none RELEASE_SHA) == "$FIPE_PREVIOUS_SHA" ]] \
  || die "release atual mudou durante a preparacao; rode o script de novo"
assert_deploy_data_compatibility_gate "$FIPE_RELEASE_SHA"
assert_release_not_rollback_blocked "$FIPE_RELEASE_SHA"
assert_registered_release_compatible "$FIPE_RELEASE_SHA" "$FIPE_APP_IMAGE" "$FIPE_MIGRATOR_IMAGE"
ensure_runtime_directories

export RELEASE_SHA=$FIPE_RELEASE_SHA
export APP_IMAGE=$FIPE_APP_IMAGE
export MIGRATOR_IMAGE=$FIPE_MIGRATOR_IMAGE

FIPE_PREVIOUS_STATE=$(snapshot_current_release)
trap 'on_deploy_failure $?' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# Registra como voltar atras com "deploy-fipe.sh rollback".
{
  printf 'PREVIOUS_SLOT=%s\n' "$FIPE_CURRENT_SLOT"
  printf 'PREVIOUS_RELEASE_SHA=%s\n' "$FIPE_PREVIOUS_SHA"
  printf 'PREVIOUS_APP_IMAGE=%s\n' "$FIPE_PREVIOUS_APP"
  printf 'PREVIOUS_MIGRATOR_IMAGE=%s\n' "$FIPE_PREVIOUS_MIGRATOR"
  printf 'CANDIDATE_SLOT=%s\n' "$FIPE_CANDIDATE_SLOT"
  printf 'CANDIDATE_RELEASE_SHA=%s\n' "$FIPE_RELEASE_SHA"
} > "$FIPE_MANUAL_STATE.tmp"
chmod 0600 "$FIPE_MANUAL_STATE.tmp"
mv -f -- "$FIPE_MANUAL_STATE.tmp" "$FIPE_MANUAL_STATE"

log "preparando release $FIPE_RELEASE_SHA no slot $FIPE_CANDIDATE_SLOT"
pin_migrator_image "$FIPE_RELEASE_SHA" "$FIPE_MIGRATOR_IMAGE"
ensure_upload_volume_permissions "$FIPE_MIGRATOR_IMAGE"
compose up -d --wait --wait-timeout 120 db
compose exec -T db /opt/baruch/bin/reconcile-database-roles.sh

write_deploy_journal prepared "$FIPE_CURRENT_SLOT" "$FIPE_PREVIOUS_SHA" \
  "$FIPE_PREVIOUS_APP" "$FIPE_PREVIOUS_MIGRATOR" "$FIPE_CANDIDATE_SLOT" \
  "$FIPE_RELEASE_SHA" "$FIPE_APP_IMAGE" "$FIPE_MIGRATOR_IMAGE" deploy

log "backup pre-migration (o site pausa por instantes)"
# Como no deploy oficial: o backup recebe as variaveis da release candidata
# (conferem com o journal) e mantem o slot anterior quiescido ate a troca.
BARUCH_DEPLOY_LOCK_HELD=1 BARUCH_KEEP_SLOT_QUIESCED=1 \
  /opt/baruch/bin/backup.sh pre-migration
FIPE_BACKUP_DIR=$(find "$BACKUP_ROOT/pre-migration" -mindepth 1 -maxdepth 1 -type d -name '*.backup' \
  -printf '%T@ %p\n' | sort -nr | head -n 1 | cut -d' ' -f2-)

log "aplicando migrations (schema nao mudou; deve ser rapido)"
compose --profile migration run --rm migrate
compose exec -T db /opt/baruch/bin/harden-database-privileges.sh

log "subindo o slot candidato $FIPE_CANDIDATE_SLOT"
compose --profile "$FIPE_CANDIDATE_SLOT" up -d --no-deps "$FIPE_CANDIDATE_SLOT"
wait_for_slot "$FIPE_CANDIDATE_SLOT"
validate_slot_runtime "$FIPE_CANDIDATE_SLOT" "$FIPE_APP_IMAGE"
smoke_slot "$FIPE_CANDIDATE_SLOT"
write_deploy_journal candidate-ready "$FIPE_CURRENT_SLOT" "$FIPE_PREVIOUS_SHA" \
  "$FIPE_PREVIOUS_APP" "$FIPE_PREVIOUS_MIGRATOR" "$FIPE_CANDIDATE_SLOT" \
  "$FIPE_RELEASE_SHA" "$FIPE_APP_IMAGE" "$FIPE_MIGRATOR_IMAGE" deploy

log "trocando o trafego para o slot $FIPE_CANDIDATE_SLOT"
FIPE_PREVIOUS_UPSTREAM=$(save_upstream)
FIPE_SWITCH_ATTEMPTED=1
activate_upstream "$FIPE_CANDIDATE_SLOT"
write_deploy_journal proxy-switched "$FIPE_CURRENT_SLOT" "$FIPE_PREVIOUS_SHA" \
  "$FIPE_PREVIOUS_APP" "$FIPE_PREVIOUS_MIGRATOR" "$FIPE_CANDIDATE_SLOT" \
  "$FIPE_RELEASE_SHA" "$FIPE_APP_IMAGE" "$FIPE_MIGRATOR_IMAGE" deploy
smoke_proxy

register_release "$FIPE_RELEASE_SHA" "$FIPE_APP_IMAGE" "$FIPE_MIGRATOR_IMAGE" "$FIPE_CANDIDATE_SLOT" deploy
write_current_release "$FIPE_RELEASE_SHA" "$FIPE_APP_IMAGE" "$FIPE_MIGRATOR_IMAGE" "$FIPE_CANDIDATE_SLOT"
write_active_slot "$FIPE_CANDIDATE_SLOT"
write_deploy_journal state-committed "$FIPE_CURRENT_SLOT" "$FIPE_PREVIOUS_SHA" \
  "$FIPE_PREVIOUS_APP" "$FIPE_PREVIOUS_MIGRATOR" "$FIPE_CANDIDATE_SLOT" \
  "$FIPE_RELEASE_SHA" "$FIPE_APP_IMAGE" "$FIPE_MIGRATOR_IMAGE" deploy
if public_cutover_is_complete; then
  attest_public_safe_release "$FIPE_RELEASE_SHA" "$FIPE_APP_IMAGE" "$FIPE_MIGRATOR_IMAGE" "$FIPE_CANDIDATE_SLOT"
fi
clear_rollback_blocks_after_deploy "$FIPE_RELEASE_SHA"
clear_deploy_journal
prune_releases 5 "$FIPE_RELEASE_SHA" "$FIPE_PREVIOUS_SHA"

FIPE_SWITCH_ATTEMPTED=0
trap - EXIT HUP INT TERM
finalize_release_image_retention "$FIPE_RELEASE_SHA" "$FIPE_MIGRATOR_IMAGE" \
  || log "ATENCAO: retencao de imagens nao finalizada; deploy ja esta ativo"
rm -f -- "$FIPE_PREVIOUS_UPSTREAM" "$FIPE_PREVIOUS_STATE"

if [[ $FIPE_CURRENT_SLOT != "$FIPE_CANDIDATE_SLOT" ]]; then
  stop_slot "$FIPE_CURRENT_SLOT" \
    || log "slot anterior $FIPE_CURRENT_SLOT permaneceu em execucao; pare manualmente se quiser"
fi

# ---------------------------------------------------------------------------
# Verificacao final e resumo
# ---------------------------------------------------------------------------
FIPE_CANDIDATE_PORT=$(slot_port "$FIPE_CANDIDATE_SLOT")
curl --fail --silent --show-error --max-time 10 --output /dev/null \
  "http://127.0.0.1:${FIPE_CANDIDATE_PORT}/api/health"
curl --fail --silent --show-error --max-time 15 --output /dev/null https://baruchmarketplace.com/
curl --fail --silent --show-error --max-time 15 --output /dev/null https://baruchmarketplace.com/veiculos

log "============================================================"
log "DEPLOY DA FIPE REAL CONCLUIDO"
log "release ativa: $FIPE_RELEASE_SHA (slot $FIPE_CANDIDATE_SLOT)"
log "release anterior: $FIPE_PREVIOUS_SHA (slot $FIPE_CURRENT_SLOT, parado)"
log "backup pre-migration: ${FIPE_BACKUP_DIR:-ver $BACKUP_ROOT/pre-migration}"
log "para voltar atras: sudo bash $0 rollback"
log "confira um anuncio em https://baruchmarketplace.com/veiculos"
log "============================================================"
