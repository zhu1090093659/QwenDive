#!/usr/bin/env bash
# Launch QwenDive CPU Gateway backed by local Strata OpenAI-compatible VLM (:8151 HTTPS/WSS).
# Usage: ./server/scripts/start_gateway_strata.sh
# Env file lookup: $QWENDIVE_ENV_FILE, or <repo_root>/.env
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
ENV_FILE="${QWENDIVE_ENV_FILE:-${REPO_ROOT}/.env}"

if [ -f "${ENV_FILE}" ]; then
  set -a
  # shellcheck disable=SC1090
  source "${ENV_FILE}"
  set +a
fi

export CUDA_VISIBLE_DEVICES=""
export QWENDIVE_CPU_GATEWAY="${QWENDIVE_CPU_GATEWAY:-1}"
export QWENDIVE_VLLM_URL="${QWENDIVE_VLLM_URL:-http://127.0.0.1:8080/v1}"
export QWENDIVE_VLLM_MODEL="${QWENDIVE_VLLM_MODEL:-qwen4-35b-a3b-ud-iq4_xs}"
export PYTHONPATH="${REPO_ROOT}:${PYTHONPATH:-}"

if [ -z "${QWENDIVE_TOKEN:-}" ]; then
  echo "[QwenDive] ERROR: QWENDIVE_TOKEN is required (set it in ${ENV_FILE} or environment)." >&2
  exit 1
fi
if [ -z "${QWENDIVE_VLLM_API_KEY:-}" ]; then
  echo "[QwenDive] ERROR: QWENDIVE_VLLM_API_KEY is required for Strata Bearer auth." >&2
  exit 1
fi

PORT="${PORT:-${1:-8151}}"
HOST="${HOST:-${2:-0.0.0.0}}"
CERT_DIR="${QWENDIVE_CERT_DIR:-${REPO_ROOT}/certs}"
mkdir -p "${CERT_DIR}"

if [ ! -f "${CERT_DIR}/key.pem" ] || [ ! -f "${CERT_DIR}/cert.pem" ]; then
  echo "[QwenDive] TLS certificate not found in ${CERT_DIR}. Generating self-signed cert..."
  openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout "${CERT_DIR}/key.pem" \
    -out "${CERT_DIR}/cert.pem" \
    -days 3650 \
    -subj "/CN=qwendive-gateway" \
    -addext "subjectAltName=DNS:localhost,IP:127.0.0.1"
  chmod 600 "${CERT_DIR}/key.pem"
fi

PYTHON_BIN="${QWENDIVE_PYTHON:-${REPO_ROOT}/.venv/bin/python}"
if [ ! -x "${PYTHON_BIN}" ]; then
  PYTHON_BIN="python3"
fi

echo "[QwenDive] Starting Strata-backed CPU gateway on ${HOST}:${PORT} -> ${QWENDIVE_VLLM_URL} (model=${QWENDIVE_VLLM_MODEL})"
exec "${PYTHON_BIN}" -m uvicorn server.gateway:app \
  --host "${HOST}" --port "${PORT}" \
  --ws-max-size 16777216 \
  --ws-per-message-deflate false \
  --ssl-keyfile "${CERT_DIR}/key.pem" \
  --ssl-certfile "${CERT_DIR}/cert.pem"
