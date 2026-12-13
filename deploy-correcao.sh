#!/usr/bin/env bash
# Atualizacao da Baruch Marketplace: SOMENTE a correcao de publicacao
# automatica (auto-vinculo do anuncio aprovado ao plano). Sem FIPE,
# sem mudanca no banco de dados, sem migration.
#
# O que este script faz, nesta ordem:
#   1. Confere se o servidor esta no formato esperado (so leitura).
#   2. Baixa o codigo novo e confere a integridade (sha256).
#      Se nao bater, para sem alterar nada.
#   3. Faz backup do banco de dados e guarda a imagem atual do site.
#   4. Constroi a imagem nova com o site ainda no ar.
#      Se a construcao falhar, para sem tocar no site.
#   5. Troca somente o contêiner do site (app). Banco e arquivos
#      enviados (uploads) nao sao tocados.
#   6. Espera o site ficar saudavel e testa a pagina de saude.
#      Se nao ficar saudavel, volta sozinho para a versao anterior.
set -euo pipefail

FONTE_URL="https://files.catbox.moe/afvd1y.gz"
FONTE_SHA256="c1b3ae5c8cd13125fa422686e52a499dd693057e116852096d927d80941d46ec"

PROJETO_DIR="/opt/marketplace"
COMPOSE_FILE="docker-compose.deploy.yml"
APP_CONTAINER="marketplace-automotivo-app-1"
DB_CONTAINER="marketplace-automotivo-db-1"
APP_IMAGE="marketplace-automotivo-app"
TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP_TAG="backup-${TIMESTAMP}"
BACKUP_DIR="${PROJETO_DIR}/backups"
BACKUP_DB="${BACKUP_DIR}/banco-antes-correcao-${TIMESTAMP}.sql.gz"

log() { echo "[baruch] $*"; }
erro() { echo "[baruch] ERRO: $*" >&2; }

# ---------------------------------------------------------------------------
# 1. Conferencias iniciais (somente leitura)
# ---------------------------------------------------------------------------
if [ "$(id -u)" -ne 0 ]; then
  erro "rode como root: bash /root/d.sh"
  exit 1
fi

log "Conferindo o servidor (nada sera alterado nesta etapa)..."

if [ ! -f "${PROJETO_DIR}/${COMPOSE_FILE}" ]; then
  erro "nao encontrei ${PROJETO_DIR}/${COMPOSE_FILE}. Parando sem alterar nada."
  exit 1
fi

for c in "$APP_CONTAINER" "$DB_CONTAINER"; do
  if ! docker inspect "$c" >/dev/null 2>&1; then
    erro "contêiner ${c} nao encontrado. Parando sem alterar nada."
    exit 1
  fi
done

if ! docker image inspect "${APP_IMAGE}:latest" >/dev/null 2>&1; then
  erro "imagem ${APP_IMAGE}:latest nao encontrada. Parando sem alterar nada."
  exit 1
fi

# Espaco livre: a construcao da imagem precisa de alguns GB.
LIVRE_KB="$(df -Pk "$PROJETO_DIR" | awk 'NR==2 {print $4}')"
MIN_KB=$((8 * 1024 * 1024))
if [ "$LIVRE_KB" -lt "$MIN_KB" ]; then
  erro "espaco em disco insuficiente (menos de 8 GB livres). Parando sem alterar nada."
  exit 1
fi
log "Servidor conferido: projeto, contêineres, imagem atual e espaco em disco OK."

# ---------------------------------------------------------------------------
# 2. Baixar o codigo novo e conferir a integridade
# ---------------------------------------------------------------------------
TMP_DIR="$(mktemp -d /tmp/baruch-correcao.XXXXXX)"
trap 'rm -rf "$TMP_DIR"' EXIT

log "Baixando o codigo novo..."
curl -fSL --retry 3 -o "${TMP_DIR}/fonte.tar.gz" "$FONTE_URL"

log "Conferindo a integridade do arquivo baixado..."
echo "${FONTE_SHA256}  ${TMP_DIR}/fonte.tar.gz" | sha256sum -c - >/dev/null || {
  erro "o arquivo baixado nao confere (sha256 diferente). Parando sem alterar nada."
  exit 1
}
log "Arquivo conferido, integridade OK."

mkdir -p "${TMP_DIR}/codigo"
tar -xzf "${TMP_DIR}/fonte.tar.gz" -C "${TMP_DIR}/codigo"
if [ ! -f "${TMP_DIR}/codigo/Dockerfile" ]; then
  erro "o pacote baixado nao contem o Dockerfile esperado. Parando sem alterar nada."
  exit 1
fi

# ---------------------------------------------------------------------------
# 3. Backup antes de qualquer mudanca
# ---------------------------------------------------------------------------
log "Fazendo backup do banco de dados..."
mkdir -p "$BACKUP_DIR"
docker exec "$DB_CONTAINER" sh -c 'pg_dump -U "$POSTGRES_USER" "$POSTGRES_DB"' \
  | gzip > "$BACKUP_DB"
if [ ! -s "$BACKUP_DB" ]; then
  erro "o backup do banco saiu vazio. Parando sem alterar o site."
  exit 1
fi
log "Backup do banco salvo em: ${BACKUP_DB}"

log "Guardando a imagem atual do site para poder voltar atras..."
docker tag "${APP_IMAGE}:latest" "${APP_IMAGE}:${BACKUP_TAG}"
log "Imagem atual guardada como: ${APP_IMAGE}:${BACKUP_TAG}"

# ---------------------------------------------------------------------------
# 4. Construir a imagem nova (site continua no ar durante a construcao)
# ---------------------------------------------------------------------------
log "Construindo a versao nova do site (pode demorar alguns minutos; o site segue no ar)..."
if ! docker build --target runner -t "${APP_IMAGE}:nova" "${TMP_DIR}/codigo"; then
  erro "a construcao da versao nova falhou. O site atual nao foi tocado."
  exit 1
fi
log "Versao nova construida."

# ---------------------------------------------------------------------------
# 5. Trocar somente o contêiner do site (app)
#    Banco de dados e uploads nao sao tocados. Sem migration/seed.
# ---------------------------------------------------------------------------
voltar_atras() {
  log "Voltando para a versao anterior do site..."
  docker tag "${APP_IMAGE}:${BACKUP_TAG}" "${APP_IMAGE}:latest"
  (cd "$PROJETO_DIR" && docker compose -f "$COMPOSE_FILE" up -d --no-deps app) || true
  log "Versao anterior restaurada. O backup do banco esta em: ${BACKUP_DB}"
}

log "Trocando o site para a versao nova (alguns segundos fora do ar)..."
docker tag "${APP_IMAGE}:nova" "${APP_IMAGE}:latest"
if ! (cd "$PROJETO_DIR" && docker compose -f "$COMPOSE_FILE" up -d --no-deps app); then
  erro "falha ao subir a versao nova."
  voltar_atras
  exit 1
fi

# ---------------------------------------------------------------------------
# 6. Esperar ficar saudavel e testar
# ---------------------------------------------------------------------------
log "Esperando o site ficar saudavel (ate 3 minutos)..."
SAUDAVEL=0
for _ in $(seq 1 36); do
  STATUS="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$APP_CONTAINER" 2>/dev/null || echo "desconhecido")"
  if [ "$STATUS" = "healthy" ]; then
    SAUDAVEL=1
    break
  fi
  sleep 5
done

if [ "$SAUDAVEL" -ne 1 ]; then
  erro "o site nao ficou saudavel a tempo."
  docker logs --tail 50 "$APP_CONTAINER" || true
  voltar_atras
  exit 1
fi

if ! curl -fsS --max-time 10 http://127.0.0.1:3000/api/health >/dev/null; then
  erro "o teste de saude do site falhou."
  voltar_atras
  exit 1
fi

log "Pronto! A correcao esta no ar e o site esta saudavel."
log "Backup do banco: ${BACKUP_DB}"
log "Imagem da versao anterior: ${APP_IMAGE}:${BACKUP_TAG}"
log "Se um dia precisar voltar atras manualmente, rode:"
log "  docker tag ${APP_IMAGE}:${BACKUP_TAG} ${APP_IMAGE}:latest"
log "  cd ${PROJETO_DIR} && docker compose -f ${COMPOSE_FILE} up -d --no-deps app"
