
# Пример отказоустойчивого кластера Tarantool (Cartridge) с failover и HAProxy

Этот репозиторий демонстрирует, как развернуть отказоустойчивый кластер Tarantool на базе Tarantool Cartridge с включённым failover и балансировщиком HAProxy. Цель — предоставить технически корректный, воспроизводимый пример инфраструктуры для production-среды. Само приложение `cartridge_app` здесь служит только оболочкой для развёртывания кластера (его бизнес‑логика в рамках примера не важна).

Ключевые особенности:
- Топология с двумя шардовыми репликасетами хранения (по 3 реплики в каждом) и двумя роутерами.
- Stateful failover на базе Tarantool Stateboard. (В production лучше использовать ETCD)
- HAProxy для публикации HTTP UI и TCP‑доступа.
- Полностью разворачивается одной командой через Docker Compose.


## Архитектура и топология

Состав кластера (все инстансы Tarantool запускаются в одном контейнере `tarantool-cluster`):

- Репликасет `storage-1`:
  - `storage-1-replica-0` — порт 3301 (HTTP 8081)
  - `storage-1-replica-1` — порт 3302 (HTTP 8082)
  - `storage-1-replica-2` — порт 3303 (HTTP 8083)
- Репликасет `storage-2`:
  - `storage-2-replica-0` — порт 3304 (HTTP 8084)
  - `storage-2-replica-1` — порт 3305 (HTTP 8085)
  - `storage-2-replica-2` — порт 3306 (HTTP 8086)
- Роутеры:
  - `router-1` — порт 3307 (HTTP 8087)
  - `router-2` — порт 3308 (HTTP 8088)
- Stateboard: порт 4401

Файлы конфигурации топологии:
- `docker/tarantool/cartridge_app/instances.yml` — объявляет инстансы и их порты.
- `docker/tarantool/cartridge_app/replicasets.yml` — объединяет инстансы в репликасеты и назначает роли (`vshard-storage`, `vshard-router`, `failover-coordinator`, `leader_promotion`).
- `docker/tarantool/cartridge_app/failover.yml` — включает stateful failover на базе stateboard.


## HAProxy

HAProxy разворачивается отдельным контейнером `haproxy` и публикует два фронтенда:

- HTTP UI Tarantool Cartridge:
  - Внешний порт: `8181`
  - Проксируется на HTTP интерфейсы роутеров: `tarantool-cluster:8087` и `:8088`
  - Конфигурация: `docker/haproxy/haproxy.cfg` (секции `http_frontend`/`http_routers`)

- TCP (бинарный протокол Tarantool):
  - Внешний порт: `3331`
  - Проксируется на `tarantool-cluster:3307` и `:3308` (На роутеры)
  - Конфигурация: `docker/haproxy/haproxy.cfg` (секции `tarantool_frontend`/`tarantool_routers`)

Важно: для клиентских приложений, работающих с vshard, в production обычно подключаются к роутерам (в данном примере это порты 3307/3308) через haproxy (в данном случае порт 3331).

## Сетевые порты и пробросы

Docker Compose публикует следующие порты хоста:
Для отладки порты на `tarantool-cluster` все открыты.
- Tarantool HTTP UI инстансов: 8081–8088 → 8081–8088 контейнера `tarantool-cluster` 
- Tarantool бинарные порты: 3301–3308 → 3301–3308 контейнера `tarantool-cluster`
- Stateboard: 4401 → 4401 контейнера `tarantool-cluster`
- HAProxy → Router-1/2:
  - 8181 → HTTP UI (балансировка на 8087/8088)
  - 3331 → TCP (балансировка на 3307/3308)

Healthcheck сервиса `tarantool-cluster` выполняется по `http://localhost:8181/ready`.


## Требования

- Docker 24+ и Docker Compose v2
- x86_64/amd64 окружение (образы помечены `platform: linux/amd64`)


## Быстрый старт

1) Клонируйте репозиторий и перейдите в его каталог.

2) Запустите кластер и балансировщик:

   docker compose up -d --build

3) Дождитесь, пока сервисы станут здоровыми:

   - Проверка готовности роутера: `curl -sS http://localhost:8181/ready` (ожидается HTTP 200)
   - Просмотр статуса контейнеров: `docker compose ps`

4) Откройте веб‑интерфейс Tarantool Cartridge через HAProxy:

   http://localhost:8181

   Также можно обратиться напрямую к каждому роутеру:

   - http://localhost:8087
   - http://localhost:8088


## Проверка отказоустойчивости (failover)

В примере включён stateful failover через stateboard. Для проверки:

1) Откройте UI (http://localhost:8181) и убедитесь, что кластер в состоянии Healthy. На вкладке Topology видно, какой инстанс является лидером (master) в каждом репликасете.

2) Инициируйте отказ одного из лидеров хранения. Например, остановим `storage-1-replica-0` внутри контейнера:

   docker exec -it tarantool-cluster bash -lc "cd /usr/share/tarantool/cartridge_app && cartridge stop cartridge_app.storage-1-replica-0"

3) Обновите UI и дождитесь автоматического выбора нового лидера в репликасете `storage-1`. Stateboard и встроенный failover назначат новую мастер‑ноду.

4) Вернуть узел обратно можно командой:

   docker exec -it tarantool-cluster bash -lc "cd /usr/share/tarantool/cartridge_app && cartridge start cartridge_app.storage-1-replica-0"

Примечание:
- Готовность кластера также можно проверять через `/ready` на активном роутере: `curl -f http://localhost:8087/ready`.


## Данные и логи

- Данные и журналы Tarantool хранятся в контейнере в `/var/lib/tarantool`. В Compose определён том `tarantool-data`, который монтируется в `/var/lib/tarantool` и переживает рестарты контейнера.
- Логи HAProxy пишутся в `./logs/haproxy/haproxy.log` на хосте (см. `docker-compose.yml`).
- Для Tarantool предусмотрена директория `./logs/tarantool`, примонтированная как `/var/log/tarantool`. Фактическое расположение и формат логов Tarantool зависят от режима запуска Cartridge и настроек; при необходимости скорректируйте путь вывода логов в соответствии с вашими SRE‑стандартами.


## Остановка и очистка

- Остановить сервисы:

  docker compose down

- Полностью удалить с данными (включая том с данными Tarantool):

  docker compose down -v


## Рекомендации для production

- Балансировка TCP на роутеры: перенастройте backend `tarantool_routers` в `docker/haproxy/haproxy.cfg` на порты 3307/3308.
- Безопасность и доступ:
  - Настройте аутентификацию в приложении/кластерных ролях.
  - Ограничьте доступ к UI и бинарным портам по сети (Firewall, mTLS, TLS‑терминация на HAProxy).
  - Храните пароли (напр. stateboard/etcd) в секретах.
- Мониторинг и алертинг:
  - Экспорт метрик Tarantool/Cartridge (Prometheus, Graphite) и логов (ELK/Opensearch).
  - Следите за здоровьем репликации, ролью мастера и lag.
- Резервное копирование и восстановление:
  - Бэкапьте снапшоты и WAL из `/var/lib/tarantool` (том `tarantool-data`). Удобно использовать ansible playbook tarantool cartridge.
  - Тестируйте восстановление и переключение в DR.
- Обновления:
  - Проводите rolling‑обновления, соблюдая совместимость форматов и протоколов.
  - Используйте staging для прогонов миграций.


## Структура репозитория (важное)

- `docker-compose.yml` — оркестрация контейнеров и сетей.
- `docker/tarantool/Dockerfile` — образ с Cartridge CLI и зависимостями.
- `docker/tarantool/entrypoint.sh` — запуск всех инстансов, сборка зависимостей, healthchecks.
- `docker/tarantool/cartridge_app/*` — конфигурация Cartridge‑приложения (только для кластера; бизнес‑логика не рассматривается):
  - `instances.yml`, `replicasets.yml`, `failover.yml` — ключевые файлы топологии.
- `docker/haproxy/haproxy.cfg` — конфигурация HAProxy.
- `logs/*` — директории/файлы логов на хосте.


## Частые вопросы

— Как изменить количество реплик или репликасетов?
  Измените `instances.yml` и `replicasets.yml` (и, при необходимости, проброс портов в `docker-compose.yml`), затем пересоберите/перезапустите: `docker compose up -d --build`.

— Почему UI доступен и на 8087/8088, и на 8181?
  8087/8088 — прямые HTTP интерфейсы роутеров; 8181 — опубликован через HAProxy с проверкой здоровья и балансировкой.

— Куда подключаться клиентскому приложению?
  В типовом vshard‑сценарии — к роутеру(ам). В данном примере логично использовать HAProxy (VIP) и опубликовать TCP фронтенд на 3331 → 3307/3308 (роутеры). В конфигурации по умолчанию TCP фронтенд направлен на 3307/3308 как демонстрация.


## Лицензия

Пример предназначен для обучения и демонстрации. Используйте и адаптируйте под свои требования.
