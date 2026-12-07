#!/bin/bash
#
# Инициализация шардированного кластера MongoDB и наполнение данными.
# Запуск: ./scripts/mongo-init.sh (после `docker compose up -d`).
#
set -e

cd "$(dirname "$0")/.."

# Выполняет JS-код в mongosh на указанном сервисе: mongo <service> <port> <js>
mongo() {
  docker compose exec -T "$1" mongosh --port "$2" --quiet --eval "$3"
}

# Ждёт, пока инстанс MongoDB начнёт отвечать на ping.
wait_for() {
  echo "Ожидание $1:$2 ..."
  until mongo "$1" "$2" "db.adminCommand('ping').ok" >/dev/null 2>&1; do
    sleep 2
  done
}

# Ждёт, пока в replica set выберется PRIMARY.
wait_for_primary() {
  echo "Ожидание выбора PRIMARY на $1:$2 ..."
  until [ "$(mongo "$1" "$2" 'rs.status().members.some(m => m.stateStr === "PRIMARY")' 2>/dev/null)" = "true" ]; do
    sleep 2
  done
}

# Инициализирует replica set, если он ещё не настроен: init_rs <service> <port> <config>.
# Повторный запуск скрипта не меняет уже настроенный replica set.
init_rs() {
  mongo "$1" "$2" "
try {
  rs.status();
  print('replica set уже настроен');
} catch (e) {
  if (e.codeName !== 'NotYetInitialized') throw e;
  print('rs.initiate: ' + rs.initiate($3).ok);
}"
}

wait_for configSrv 27017
wait_for shard1 27018
wait_for shard2 27019

echo "1. Инициализация сервера конфигурации (replica set config_server)"
init_rs configSrv 27017 '{
  _id: "config_server",
  configsvr: true,
  members: [{ _id: 0, host: "configSrv:27017" }]
}'

echo "2. Инициализация шарда shard1"
init_rs shard1 27018 '{
  _id: "shard1",
  members: [{ _id: 0, host: "shard1:27018" }]
}'

echo "3. Инициализация шарда shard2"
init_rs shard2 27019 '{
  _id: "shard2",
  members: [{ _id: 0, host: "shard2:27019" }]
}'

wait_for_primary configSrv 27017
wait_for_primary shard1 27018
wait_for_primary shard2 27019
wait_for mongos_router 27020

# addShard, enableSharding и shardCollection не меняют уже настроенный кластер
echo "4. Добавление шардов в кластер и шардирование коллекции somedb.helloDoc"
mongo mongos_router 27020 '
sh.addShard("shard1/shard1:27018");
sh.addShard("shard2/shard2:27019");
sh.enableSharding("somedb");
sh.shardCollection("somedb.helloDoc", { name: "hashed" }).ok'

echo "5. Наполнение коллекции somedb.helloDoc (только если коллекция пуста)"
mongo mongos_router 27020 '
const coll = db.getSiblingDB("somedb").helloDoc;
const existing = coll.countDocuments();
if (existing > 0) {
  print("Коллекция уже содержит документов: " + existing + ", наполнение пропущено");
} else {
  const docs = [];
  for (let i = 0; i < 1000; i++) docs.push({ age: i, name: "ly" + i });
  const res = coll.insertMany(docs);
  print("Вставлено документов: " + Object.keys(res.insertedIds).length);
}'

echo "6. Проверка количества документов"
COUNT='db.getSiblingDB("somedb").helloDoc.countDocuments()'
echo "Всего (mongos_router): $(mongo mongos_router 27020 "$COUNT")"
echo "shard1: $(mongo shard1 27018 "$COUNT")"
echo "shard2: $(mongo shard2 27019 "$COUNT")"
