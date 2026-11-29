NET_NAME=$(docker network ls --filter "name=dining_internal" --format "{{.Name}}" | head -n 1)

docker run --rm --network "${NET_NAME}" \
  -e DB_HOST=mariadb \
  -e MARIADB_DATABASE=flpoly_dining \
  -e MARIADB_USER=dining_app \
  -e MARIADB_PASSWORD_FILE=/run/secrets/dining_db_password \
  -e OLLAMA_URLS="http://ollama-1:11434,http://ollama-2:11434" \
  -e OLLAMA_EMBED_MODEL="nomic-embed-text" \
  --mount type=bind,src="$(pwd)/secrets/db_password.txt",dst=/run/secrets/dining_db_password,ro \
  -v "$(pwd)/ingest_dining.py:/app/ingest_dining.py:ro" \
  python:3.12-slim bash -c "pip install -q pymysql && python /app/ingest_dining.py"