#!/bin/bash
#
# Инициализация шардированного кластера MongoDB с репликацией и наполнение данными.
# Каждый шард — replica set из трёх реплик.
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

# Инициализирует replica set шарда из трёх реплик: init_shard <shard> <port>
init_shard() {
  local rs=$1 port=$2
  init_rs "${rs}-1" "$port" "{
  _id: '${rs}',
  members: [
    { _id: 0, host: '${rs}-1:${port}', priority: 2 },
    { _id: 1, host: '${rs}-2:${port}' },
    { _id: 2, host: '${rs}-3:${port}' }
  ]
}"
}

wait_for configSrv 27017
for i in 1 2 3; do wait_for "shard1-$i" 27018; done
for i in 1 2 3; do wait_for "shard2-$i" 27019; done

echo "1. Инициализация сервера конфигурации (replica set config_server)"
init_rs configSrv 27017 '{
  _id: "config_server",
  configsvr: true,
  members: [{ _id: 0, host: "configSrv:27017" }]
}'

echo "2. Инициализация replica set shard1 (shard1-1, shard1-2, shard1-3)"
init_shard shard1 27018

echo "3. Инициализация replica set shard2 (shard2-1, shard2-2, shard2-3)"
init_shard shard2 27019

wait_for_primary configSrv 27017
wait_for_primary shard1-1 27018
wait_for_primary shard2-1 27019
wait_for mongos_router 27020

# addShard, enableSharding и shardCollection не меняют уже настроенный кластер
echo "4. Добавление шардов в кластер и шардирование коллекции somedb.helloDoc"
mongo mongos_router 27020 '
sh.addShard("shard1/shard1-1:27018,shard1-2:27018,shard1-3:27018");
sh.addShard("shard2/shard2-1:27019,shard2-2:27019,shard2-3:27019");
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
  // w: 3 — запись подтверждается только после копирования на все 3 реплики шарда
  const res = coll.insertMany(docs, { writeConcern: { w: 3, wtimeout: 15000 } });
  print("Вставлено документов: " + Object.keys(res.insertedIds).length);
}'

echo "6. Проверка"
echo "Всего документов (mongos_router): $(mongo mongos_router 27020 'db.getSiblingDB("somedb").helloDoc.countDocuments()')"

# Состояние replica set и количество документов на каждой реплике
RS_STATUS='rs.status().members.map(m => m.name + " " + m.stateStr).join("\n")'
COUNT='db.getMongo().setReadPref("primaryPreferred"); db.getSiblingDB("somedb").helloDoc.countDocuments()'
for shard in shard1:27018 shard2:27019; do
  name=${shard%%:*} port=${shard##*:}
  echo "Replica set $name, реплик: $(mongo "${name}-1" "$port" 'rs.status().members.length')"
  mongo "${name}-1" "$port" "$RS_STATUS"
  for i in 1 2 3; do
    echo "  ${name}-$i: документов $(mongo "${name}-$i" "$port" "$COUNT")"
  done
done
