#!/usr/bin/env bash
# Local development helper using venv
set -e

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
BACKEND_DIR="$ROOT_DIR/backend"
FRONTEND_DIR="$ROOT_DIR/frontend"
VENV_DIR="$BACKEND_DIR/.venv"

usage() {
  echo "Usage: $0 [backend|frontend|all|setup]"
  echo ""
  echo "  setup     Create venv and install backend deps + frontend node_modules"
  echo "  backend   Activate venv and start uvicorn (port 8000)"
  echo "  frontend  Start Vite dev server (port 5173)"
  echo "  all       Run backend and frontend concurrently (requires setup first)"
}

setup() {
  echo "==> Setting up backend venv..."
  python3.13 -m venv "$VENV_DIR"
  "$VENV_DIR/bin/pip" install --upgrade pip -q
  "$VENV_DIR/bin/pip" install -r "$BACKEND_DIR/requirements.txt"
  echo "==> Backend venv ready at backend/.venv"

  echo "==> Installing frontend node_modules..."
  cd "$FRONTEND_DIR" && npm install
  echo "==> Frontend ready"
}

start_backend() {
  if [ ! -d "$VENV_DIR" ]; then
    echo "No venv found. Run: $0 setup"
    exit 1
  fi
  echo "==> Starting backend on http://localhost:8000"
  echo "    Docs: http://localhost:8000/docs"
  cd "$BACKEND_DIR"
  "$VENV_DIR/bin/uvicorn" main:app --reload --host 0.0.0.0 --port 8000
}

start_frontend() {
  if [ ! -d "$FRONTEND_DIR/node_modules" ]; then
    echo "node_modules not found. Run: $0 setup"
    exit 1
  fi
  echo "==> Starting frontend on http://localhost:5173"
  cd "$FRONTEND_DIR" && npm run dev
}

start_all() {
  trap 'kill 0' INT TERM
  start_backend &
  BACKEND_PID=$!
  sleep 1   # give uvicorn a moment before starting frontend
  start_frontend &
  FRONTEND_PID=$!
  wait $BACKEND_PID $FRONTEND_PID
}

case "${1:-}" in
  setup)    setup ;;
  backend)  start_backend ;;
  frontend) start_frontend ;;
  all)      start_all ;;
  *)        usage; exit 1 ;;
esac
