# Мобильный мир: шардирование, репликация и кеширование MongoDB

Проектная работа 4 спринта. Стенд приложения `pymongo-api` с шардированной и реплицированной MongoDB и кешем в Redis.

Финальная реализация лежит в директории [`sharding-repl-cache`](sharding-repl-cache).

## Структура репозитория

| Путь | Что внутри |
|------|------------|
| [`schema.drawio`](schema.drawio) | Схемы архитектуры (задания 1, 5, 6). Итоговая схема — страница «5. CDN» |
| [`mongo-sharding`](mongo-sharding) | Задание 2: шардирование, 2 шарда |
| [`mongo-sharding-repl`](mongo-sharding-repl) | Задание 3: шардирование + репликация, по 3 реплики на шард |
| [`sharding-repl-cache`](sharding-repl-cache) | Задание 4: шардирование + репликация + кеширование в Redis. **Финальная реализация** |
| `compose.yaml`, `api_app`, `scripts` | Исходный стенд: одна нода MongoDB |

Каждая директория содержит свой `README.md` с подробными шагами настройки и проверки.

## Схемы

Файл [`schema.drawio`](schema.drawio) содержит 5 страниц:

1. **Шардирование** — `mongos_router`, `configSrv`, шарды `shard1` и `shard2`.
2. **Репликация** — каждый шард стал replica set из трёх реплик: `shard1-1..3`, `shard2-1..3`.
3. **Кеширование** — добавлен `redis` для кеша запросов приложения.
4. **API Gateway и Consul** — 3 инстанса `pymongo-api`, балансировка через `api-gateway`, Service Discovery через кластер Consul.
5. **CDN** — итоговая схема. Пользователи из разных регионов получают статику с edge-серверов CDN. CDN берёт статику из хранилища `static-storage`.

## Как запустить финальный стенд

Требования: Docker с Docker Compose, минимум 2 CPU и 4 ГБ ОЗУ.

1. Перейдите в директорию финальной реализации:

   ```shell
   cd sharding-repl-cache
   ```

2. Запустите сервисы:

   ```shell
   docker compose up -d
   ```

3. Настройте репликацию и шардирование, наполните базу данными:

   ```shell
   ./scripts/mongo-init.sh
   ```

   Скрипт выполняется около минуты. Скрипт настраивает replica set для сервера конфигурации и каждого шарда, добавляет шарды в кластер и вставляет 1000 документов в коллекцию `somedb.helloDoc`. В конце скрипт выводит состояние реплик и количество документов на каждой реплике. Скрипт можно запускать повторно: уже настроенные replica set и данные скрипт не меняет.

4. Проверьте, что все сервисы запущены:

   ```shell
   docker compose ps
   ```

   Должно быть 10 сервисов: `configSrv`, `shard1-1..3`, `shard2-1..3`, `mongos_router`, `redis`, `pymongo_api`.

Подробные шаги настройки вручную описаны в [`sharding-repl-cache/README.md`](sharding-repl-cache/README.md).

## Состав финального стенда

| Сервис | Роль | Порт |
|--------|------|------|
| `configSrv` | сервер конфигурации (replica set `config_server`) | 27017 |
| `shard1-1`, `shard1-2`, `shard1-3` | реплики шарда 1 (replica set `shard1`) | 27018 |
| `shard2-1`, `shard2-2`, `shard2-3` | реплики шарда 2 (replica set `shard2`) | 27019 |
| `mongos_router` | роутер, точка входа в MongoDB для приложения | 27020 |
| `redis` | кеш запросов приложения | 6379 |
| `pymongo_api` | приложение `kazhem/pymongo_api:1.0.0` | 8080 |

Наружу открыт только порт приложения `8080`.

## Как проверить

### Информация о MongoDB и кеше

Откройте в браузере http://localhost:8080. Если стенд запущен на виртуальной машине, используйте её внешний IP:

```shell
curl --silent http://ifconfig.me
```

Приложение вернёт JSON. Ключевые поля:

| Поле | Ожидаемое значение |
|------|--------------------|
| `mongo_topology_type` | `Sharded` |
| `collections.helloDoc.documents_count` | `1000` |
| `shards.shard1` | `shard1/shard1-1:27018,shard1-2:27018,shard1-3:27018` — 3 реплики |
| `shards.shard2` | `shard2/shard2-1:27019,shard2-2:27019,shard2-3:27019` — 3 реплики |
| `cache_enabled` | `true` |

### Количество документов в каждом шарде

```shell
docker compose exec -T mongos_router mongosh --port 27020 --quiet <<EOF
use somedb
db.helloDoc.getShardDistribution()
EOF
```

### Количество реплик

```shell
docker compose exec -T shard1-1 mongosh --port 27018 --quiet <<EOF
rs.status().members.map(m => m.name + " " + m.stateStr)
EOF
```

Ожидаемый результат: одна реплика `PRIMARY` и две реплики `SECONDARY`. Для шарда 2 используйте сервис `shard2-1` и порт `27019`.

### Кеширование

```shell
for i in 1 2 3; do curl -s -o /dev/null -w "вызов $i: %{time_total} c\n" http://localhost:8080/helloDoc/users; done
```

Первый вызов занимает больше 1 секунды. Второй и следующие вызовы приложение берёт из Redis, они занимают меньше 100 мс. Кеш хранит ответ 60 секунд.

### Документация API

Swagger доступен по адресу http://localhost:8080/docs.

## Как остановить

```shell
docker compose down -v
```

Флаг `-v` удаляет тома с данными. После повторного запуска нужно снова выполнить `./scripts/mongo-init.sh`.

## Примечания

- Образы MongoDB (`mongo:9.0.8`) и Redis (`redis:7.2-alpine`) загружаются через зеркало `dh-mirror.gitverse.ru`.
- Образ приложения собирается из `api_app` и получает имя `kazhem/pymongo_api:1.0.0`.
- Стенды из разных директорий используют один порт `8080`. Перед запуском другого стенда остановите текущий.
- Если скрипт не запускается в WSL с ошибкой `required file not found`, у файла окончания строк Windows. Исправьте их командой `sed -i 's/\r$//' scripts/mongo-init.sh`.
