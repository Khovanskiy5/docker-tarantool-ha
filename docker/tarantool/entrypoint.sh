#!/usr/bin/env bash
# Entrypoint для Docker-контейнера с Tarantool Cartridge и etcd
# Особенности:
# - Запуск etcd с v2 API (без установки, только запуск)
# - Инициализация etcd ключей для failover
# - Запуск Tarantool кластера с graceful shutdown
# - Однократный bootstrap с retries
# - Поддержка интерактивных команд (zsh, bash и т.д.)
# - Отключаемый запуск etcd через SKIP_ETCD=1
# - Сохранение хэша rockspec для отслеживания изменений

set -Eeuo pipefail

# ============================================================================
# КОНФИГУРАЦИЯ
# ============================================================================

# Логирование
readonly LOG_INFO="[INFO]"
readonly LOG_WARN="[WARN]"
readonly LOG_ERR="[ERROR]"

log_info()  { echo "${LOG_INFO} $*" >&2; }
log_warn()  { echo "${LOG_WARN} $*" >&2; }
log_err()   { echo "${LOG_ERR} $*" >&2; }

# Таргетовое приложение
readonly APP_NAME="cartridge_app"
readonly APP_DIR="/usr/share/tarantool/${APP_NAME}"
readonly DATA_DIR="/var/lib/tarantool/data"
readonly LOG_DIR="/var/lib/tarantool/log"

# Бинарники и команды
readonly CARTRIDGE_BIN="cartridge"
readonly CURL_BIN="curl"
readonly NC_BIN="nc"

# etcd конфигурация
readonly ETCD_INSTALL_DIR="${ETCD_INSTALL_DIR:-/usr/local/bin}"
readonly ETCD_DATA_DIR="${ETCD_DATA_DIR:-/var/lib/etcd}"
readonly ETCD_BIN="${ETCD_INSTALL_DIR}/etcd"
readonly ETCD_PORT="${ETCD_PORT:-2379}"
readonly ETCD_PEER_PORT="${ETCD_PEER_PORT:-2380}"
readonly SKIP_ETCD="${SKIP_ETCD:-0}"

# Bootstrap маркер
readonly BOOTSTRAP_MARKER="${DATA_DIR}/.${APP_NAME}_bootstrapped"
readonly ROCKSPEC_FILE="${APP_DIR}/${APP_NAME}-scm-1.rockspec"
readonly ROCKSPEC_HASH_FILE="${DATA_DIR}/.${APP_NAME}_rockspec.sha256"

# Tarantool инстансы
readonly STATEBOARD_URI="localhost:4401"
declare -ra INST_TCP=(
  "localhost:3301" "localhost:3302" "localhost:3303" "localhost:3304"
  "localhost:3305" "localhost:3306" "localhost:3307" "localhost:3308"
)

# Состояние процессов
declare -i STARTED=0
declare -i ETCD_STARTED=0

# ============================================================================
# ОБРАБОТКА СИГНАЛОВ И ЗАВЕРШЕНИЕ
# ============================================================================

terminate() {
  log_warn "Получен сигнал SIGTERM/SIGINT, начинаю graceful shutdown..."
  graceful_shutdown
  exit 0
}

trap terminate SIGTERM SIGINT

graceful_shutdown() {
  set +e

  # Останавливаем Tarantool
  if [[ ${STARTED} -eq 1 ]]; then
    log_info "Останавливаю Tarantool инстансы..."
    ( cd "${APP_DIR}" && ${CARTRIDGE_BIN} stop --stateboard ) || true
    ( cd "${APP_DIR}" && ${CARTRIDGE_BIN} stop ) || true
  fi

  # Останавливаем etcd
  if [[ ${ETCD_STARTED} -eq 1 ]]; then
    log_info "Останавливаю etcd..."
    if command -v pkill &>/dev/null; then
      pkill -TERM -f "^${ETCD_BIN}" || true
    else
      ps -eo pid,cmd | awk '/[e]tcd$/ {print $1}' | xargs -r kill -TERM 2>/dev/null || true
    fi
  fi

  # Ждём завершения Tarantool-процессов
  local attempts=30
  while (( attempts > 0 )); do
    if ! has_tarantool_processes; then
      log_info "Все процессы Tarantool корректно завершены"
      break
    fi
    sleep 1
    attempts=$((attempts - 1))
  done

  # Форсируем SIGTERM для остатков
  if has_tarantool_processes; then
    log_warn "Всё ещё есть процессы Tarantool, отправляю SIGTERM..."
    if command -v pkill &>/dev/null; then
      pkill -TERM -f "tarantool.*${APP_NAME}" || true
    else
      ps -eo pid,cmd | awk '/tarantool.*'"${APP_NAME}"'/ {print $1}' | xargs -r kill -TERM 2>/dev/null || true
    fi
    sleep 2
  fi

  set -e
}

# ============================================================================
# УТИЛИТЫ
# ============================================================================

require_bin() {
  if ! command -v "$1" &>/dev/null; then
    log_err "Обязательный бинарь не найден: $1"
    exit 1
  fi
}

has_cmd() {
  command -v "$1" &>/dev/null
}

has_tarantool_processes() {
  if has_cmd pgrep; then
    pgrep -f "tarantool.*${APP_NAME}" &>/dev/null
  else
    ps aux | grep -E "tarantool.*${APP_NAME}" | grep -v grep &>/dev/null
  fi
}

compute_rockspec_hash() {
  if [[ -f "${ROCKSPEC_FILE}" ]]; then
    sha256sum "${ROCKSPEC_FILE}" | awk '{print $1}'
  else
    echo ""
  fi
}

save_rockspec_hash() {
  local hash="$1"
  if [[ -n "${hash}" ]]; then
    echo "${hash}" > "${ROCKSPEC_HASH_FILE}"
    log_info "Хэш rockspec сохранён: ${hash:0:16}..."
  fi
}

get_saved_rockspec_hash() {
  if [[ -f "${ROCKSPEC_HASH_FILE}" ]]; then
    cat "${ROCKSPEC_HASH_FILE}"
  else
    echo ""
  fi
}

wait_for_tcp() {
  local hostport="$1"
  local timeout="${2:-60}"
  local host="${hostport%:*}"
  local port="${hostport##*:}"
  local elapsed=0
  local delay=1

  log_info "Ожидаю доступности TCP ${hostport}..."

  while (( elapsed < timeout )); do
    if ${NC_BIN} -z "${host}" "${port}" &>/dev/null; then
      log_info "TCP ${hostport} доступен ✓"
      return 0
    fi

    sleep "${delay}"
    elapsed=$((elapsed + delay))

    # Экспоненциальная задержка, макс 5 сек
    if (( delay < 5 )); then
      delay=$((delay + 1))
    fi
  done

  log_err "TCP ${hostport} не стал доступен за ${timeout} сек ✗"
  return 1
}

wait_for_http_200() {
  local url="$1"
  local timeout="${2:-90}"
  local elapsed=0
  local delay=2

  log_info "Ожидаю HTTP 200 от ${url}..."

  while (( elapsed < timeout )); do
    if ${CURL_BIN} -fsS "${url}" &>/dev/null; then
      log_info "HTTP ${url} доступен ✓"
      return 0
    fi

    sleep "${delay}"
    elapsed=$((elapsed + delay))

    # Экспоненциальная задержка, макс 8 сек
    if (( delay < 8 )); then
      delay=$((delay * 2))
    fi
  done

  log_err "HTTP ${url} не отвечает за ${timeout} сек ✗"
  return 1
}

# ============================================================================
# ИНИЦИАЛИЗАЦИЯ ЗАВИСИМОСТЕЙ
# ============================================================================

ensure_directories() {
  log_info "Создаю необходимые директории..."
  mkdir -p "${DATA_DIR}" "${LOG_DIR}" "${ETCD_DATA_DIR}"
}

ensure_required_bins() {
  log_info "Проверяю обязательные бинарники..."
  require_bin "${CARTRIDGE_BIN}"
  require_bin "${NC_BIN}"
  require_bin "${CURL_BIN}"
  require_bin "sha256sum"
}

ensure_app_dependencies() {
  log_info "Проверяю зависимости приложения..."

  local need_build=0

  # Проверяем наличие .rocks
  if [[ ! -d "${APP_DIR}/.rocks" ]]; then
    log_info "Директория .rocks не найдена, требуется сборка"
    need_build=1
  else
    log_info "Директория .rocks найдена"
  fi

  # Проверяем изменения в rockspec
  local new_hash
  new_hash=$(compute_rockspec_hash)

  if [[ -z "${new_hash}" ]]; then
    log_warn "Файл rockspec не найден: ${ROCKSPEC_FILE}"
    return 0
  fi

  local saved_hash
  saved_hash=$(get_saved_rockspec_hash)

  if [[ -z "${saved_hash}" ]]; then
    log_info "Хэш rockspec не сохранён ранее, требуется первичная сборка"
    need_build=1
  elif [[ "${new_hash}" != "${saved_hash}" ]]; then
    log_info "Хэш rockspec изменился (${saved_hash:0:16}... -> ${new_hash:0:16}...), требуется пересборка"
    need_build=1
  else
    log_info "Хэш rockspec совпадает (${new_hash:0:16}...), сборка не требуется"
  fi

  if (( need_build == 1 )); then
    log_info "Запускаю сборку приложения..."
    ( cd "${APP_DIR}" && ${CARTRIDGE_BIN} build ) || {
      log_err "Ошибка при сборке приложения"
      return 1
    }
    save_rockspec_hash "${new_hash}"
    log_info "Сборка завершена ✓"
  fi

  return 0
}

# ============================================================================
# ЗАПУСК СЕРВИСОВ
# ============================================================================

start_etcd() {
  # Проверяем флаг пропуска
  if [[ "${SKIP_ETCD}" == "1" ]]; then
    log_info "Запуск etcd пропущен (SKIP_ETCD=1)"
    return 0
  fi

  # Проверяем наличие бинарника
  if [[ ! -f "${ETCD_BIN}" ]]; then
    log_err "etcd бинарник не найден: ${ETCD_BIN}"
    log_err "Проверьте путь установки etcd или установите его в ${ETCD_BIN}"
    return 1
  fi

  log_info "Запускаю etcd из ${ETCD_BIN}..."

  # Запускаем etcd в фоне с включённым v2 API
  export ETCD_ENABLE_V2=true

  "${ETCD_BIN}" \
    --enable-v2=true \
    --listen-client-urls "http://0.0.0.0:${ETCD_PORT}" \
    --advertise-client-urls "http://127.0.0.1:${ETCD_PORT}" \
    --listen-peer-urls "http://0.0.0.0:${ETCD_PEER_PORT}" \
    --initial-advertise-peer-urls "http://127.0.0.1:${ETCD_PEER_PORT}" \
    --initial-cluster "default=http://127.0.0.1:${ETCD_PEER_PORT}" \
    --initial-cluster-state "new" \
    --data-dir "${ETCD_DATA_DIR}" \
    --name "default" &

  ETCD_STARTED=1
  local etcd_pid=$!
  log_info "etcd запущен (PID: ${etcd_pid})"

  # Ждём доступности etcd на клиентском порту
  if ! wait_for_tcp "127.0.0.1:${ETCD_PORT}" 30; then
    log_err "etcd не стал доступен, failover не будет работать"
    return 1
  fi

  log_info "etcd готов к работе ✓"
  return 0
}

initialize_etcd_keys() {
  if [[ "${SKIP_ETCD}" == "1" ]]; then
    log_info "Пропускаем инициализацию ключей etcd по флагу SKIP_ETCD"
    return 0
  fi

  log_info "Инициализирую каталоги etcd для failover..."

  local keys=( "/cartridge" "/cartridgeleaders" "/cartridgereservations" )

  for key in "${keys[@]}"; do
    local response
    response=$(${CURL_BIN} -s "http://127.0.0.1:${ETCD_PORT}/v2/keys${key}" 2>/dev/null || echo "")

    if echo "${response}" | grep -q "\"key\":\"${key}\""; then
      log_info "Каталог ${key} уже существует в etcd ✓"
    else
      log_info "Каталог ${key} не найден, создаю..."
      if ${CURL_BIN} -s -X PUT "http://127.0.0.1:${ETCD_PORT}/v2/keys${key}" -d dir=true >/dev/null 2>&1; then
        log_info "Каталог ${key} успешно создан ✓"
      else
        log_warn "Не удалось создать каталог ${key} (возможна проблема с доступом или уже создан)"
      fi
    fi
  done

  return 0
}

start_tarantool_cluster() {
  log_info "Запускаю Tarantool кластер..."

  ( cd "${APP_DIR}" && ${CARTRIDGE_BIN} start -d --stateboard ) || {
    log_err "Ошибка при запуске Tarantool кластера"
    return 1
  }

  STARTED=1
  log_info "Tarantool кластер запущен ✓"

  # Даём время на полный старт инстансов
  sleep 5

  return 0
}

# ============================================================================
# BOOTSTRAP КЛАСТЕРА
# ============================================================================

bootstrap_cluster() {
  # Проверяем маркер бутстрапа
  if [[ -f "${BOOTSTRAP_MARKER}" ]]; then
    log_info "Маркер бутстрапа найден, пропускаю инициализацию кластера"
    return 0
  fi

  log_info "Начинаю инициализацию кластера..."

  # Ждём доступности всех инстансов
  log_info "Проверяю доступность всех инстансов..."
  if ! wait_for_tcp "${STATEBOARD_URI}" 60; then
    log_err "Stateboard недоступен"
    return 1
  fi

  for hp in "${INST_TCP[@]}"; do
    if ! wait_for_tcp "${hp}" 60; then
      log_err "Инстанс ${hp} недоступен"
      return 1
    fi
  done

  log_info "Все инстансы доступны ✓"

  # Пытаемся выполнить bootstrap с экспоненциальной задержкой
  local attempts=6
  local backoff=1

  for attempt in $(seq 1 ${attempts}); do
    log_info "Попытка ${attempt}/${attempts}: cartridge replicasets setup --bootstrap-vshard"

    local output
    output="$( cd "${APP_DIR}" && ${CARTRIDGE_BIN} replicasets setup --bootstrap-vshard 2>&1 )" || true

    # Проверяем результаты
    if echo "${output}" | grep -q "already bootstrapped"; then
      log_info "vshard уже инициализирован, считаю bootstrap успешным"
      touch "${BOOTSTRAP_MARKER}"
      return 0
    fi

    # Если команда успешна (exit code 0), заканчиваем
    if [[ $? -eq 0 ]]; then
      log_info "Репликасеты и vshard инициализированы ✓"
      ( cd "${APP_DIR}" && ${CARTRIDGE_BIN} failover setup ) || {
        log_warn "Не удалось настроить failover"
      }
      touch "${BOOTSTRAP_MARKER}"
      return 0
    fi

    # Если это не последняя попытка, ждём и повторяем
    if (( attempt < attempts )); then
      log_warn "Bootstrap не удался (попытка ${attempt}/${attempts}), жду ${backoff} сек и повторяю..."
      log_info "Ошибка: ${output}"
      sleep "${backoff}"
      backoff=$(( backoff < 16 ? backoff * 2 : 16 ))
    fi
  done

  log_err "Не удалось выполнить bootstrap после ${attempts} попыток ✗"
  return 1
}

# ============================================================================
# ОСНОВНАЯ ЛОГИКА
# ============================================================================

main() {
  log_info "=========================================="
  log_info "Запуск entrypoint для ${APP_NAME}"
  log_info "=========================================="

  # Если переданы аргументы, выполняем их вместо основного процесса
  # Это позволяет запускать интерактивные команды типа zsh, bash и т.д.
  if [[ $# -gt 0 ]]; then
    log_info "Переданы аргументы, запускаю их: $*"
    exec "$@"
  fi

  # Инициализация
  ensure_directories
  ensure_required_bins
  ensure_app_dependencies || {
    log_err "Ошибка при подготовке зависимостей"
    exit 1
  }

  # Запуск сервисов
  start_etcd || {
    log_warn "etcd не запустился (failover не будет работать), но продолжаю..."
  }

  # Инициализация etcd ключей
  initialize_etcd_keys || {
    log_warn "Ошибка при инициализации etcd ключей"
  }

  start_tarantool_cluster || {
    log_err "Ошибка при запуске Tarantool кластера"
    exit 1
  }

  # Bootstrap кластера
  bootstrap_cluster || {
    log_err "Ошибка при bootstrap кластера"
    graceful_shutdown
    exit 1
  }

  log_info "=========================================="
  log_info "Кластер готов к работе ✓"
  log_info "=========================================="

  # Главный loop: держим контейнер живым
  log_info "Ожидаю сигналы завершения (SIGTERM/SIGINT)..."
  while true; do
    if ! has_tarantool_processes; then
      log_warn "Процессы Tarantool отсутствуют, завершаю контейнер"
      break
    fi
    sleep 10
  done

  log_info "Контейнер завершает работу"
}

# ============================================================================
# ТОЧКА ВХОДА
# ============================================================================

main "$@"