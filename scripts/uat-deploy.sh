#!/usr/bin/env bash
# Deploy satu service ke UAT: migrasi database (backup + uji di salinan), ganti image, cek, rollback.
# Dipanggil reusable-uat-deploy.yml di runner yang berada di server UAT.
#
#   uat-deploy.sh migrate   (butuh SERVICE, APP_DIR yang sudah di-build)
#   uat-deploy.sh switch    (butuh SERVICE, NEW_IMAGE)
#
# DRY_RUN=true: migrasi hanya dijalankan pada salinan; database asli dan container tidak diubah.
set -Eeuo pipefail

UAT_DIR="${UAT_DIR:-$HOME/plicore-uat}"
COMPOSE_FILES="${COMPOSE_FILES:-docker-compose.uat.yml docker-compose.services.yml docker-compose.frontend.yml docker-compose.auth.yml docker-compose.dns.yml}"
LOCK_FILE="${LOCK_FILE:-/tmp/autodeploy.lock}"   # lock yang sama dengan cron auto-deploy.sh
SQL_IMAGE="${SQL_IMAGE:-mcr.microsoft.com/mssql/server:2022-latest}"
BACKUP_SLOTS="${BACKUP_SLOTS:-5}"
MIN_FREE_GB="${MIN_FREE_GB:-10}"
HEALTH_TIMEOUT="${HEALTH_TIMEOUT:-150}"
DRY_RUN="${DRY_RUN:-false}"
: "${SERVICE:?SERVICE wajib diisi}"

log(){ echo "[uat-deploy] $*"; }
die(){ echo "::error title=UAT deploy ($SERVICE)::$*"; exit 1; }

# service | project migrasi | startup project | nama connection string
service_db(){
  case "$SERVICE" in
    auth)       echo "src/PLI.Auth.Infrastructure|src/PLI.Auth.Api|AuthDb" ;;
    ref)        echo "src/PLI.Ref.Infrastructure|src/PLI.Ref.Api|RefDb" ;;
    client)     echo "src/PLI.Client.Infrastructure|src/PLI.Client.Api|ClientDb" ;;
    nb)         echo "src/PLI.NB.Infrastructure|src/PLI.NB.Api|NbDb" ;;
    pos)        echo "src/PLI.POS.Infrastructure|src/PLI.POS.Api|PosDb" ;;
    ps)         echo "src/PLI.Ps.Infrastructure|src/PLI.Ps.Api|PsDatabase" ;;
    billing)    echo "src/PLI.Billing.Api|src/PLI.Billing.Api|BillingDb" ;;
    accounting) echo "src/PLI.Accounting.Api|src/PLI.Accounting.Api|Accounting" ;;
    claim)      echo "src/PLI.Claim.Infrastructure|src/PLI.Claim.Api|ClaimDb" ;;
    reas)       echo "src/PLI.Reinsurance.Infrastructure|src/PLI.Reinsurance.Api|ReasDatabase" ;;
    remun)      echo "src/PLI.Remun.Infrastructure|src/PLI.Remun.Api|RemunDatabase" ;;
    file)       echo "src/PLI.File.Infrastructure|src/PLI.File.Api|FileDatabase" ;;
    cs)         echo "src/PLI.Cs.Api|src/PLI.Cs.Api|CsDb" ;;
    provider)   echo "src/PLI.Provider.Infrastructure|src/PLI.Provider.Api|ProviderDb" ;;
    gateway|frontend) echo "" ;;
    *) die "service tidak dikenal" ;;
  esac
}

compose(){
  local a=() f
  for f in $COMPOSE_FILES; do a+=(-f "$f"); done
  (cd "$UAT_DIR" && docker compose "${a[@]}" "$@")
}

# --- database -------------------------------------------------------------

conn_part(){ # $1 = server|user|password|database
  CONN="$CONN" python3 -I - "$1" <<'PY'
import os, sys
names = {"server": ("server", "data source"), "user": ("user id", "uid"),
         "password": ("password", "pwd"), "database": ("database", "initial catalog")}[sys.argv[1]]
for part in os.environ["CONN"].split(";"):
    k, _, v = part.partition("=")
    if k.strip().lower() in names:
        print(v.strip()); break
PY
}

sql(){ # T-SQL dari stdin; berhenti pada error pertama
  docker run --rm -i --network host -e SQLCMDSERVER -e SQLCMDUSER -e SQLCMDPASSWORD \
    --entrypoint /opt/mssql-tools18/bin/sqlcmd "$SQL_IMAGE" -C -b -l 20 -W -h -1 -s '|'
}

ef(){ # $1 = database, sisanya argumen dotnet-ef
  local db="$1"; shift
  local c="Server=$SQLCMDSERVER;Database=$db;User Id=$SQLCMDUSER;Password=$SQLCMDPASSWORD;TrustServerCertificate=True;Encrypt=False;MultipleActiveResultSets=True;Command Timeout=900"
  (cd "$APP_DIR" && env "ConnectionStrings__$CONN_KEY=$c" ASPNETCORE_ENVIRONMENT=Staging \
      Jwt__Issuer=uat-deploy Jwt__Audience=uat-deploy \
      Jwt__SigningKey=design_time_only_not_a_real_key_0000 Jwt__Key=design_time_only_not_a_real_key_0000 \
      dotnet-ef "$@" --connection "$c" --no-build --configuration Release \
      --project "$PROJECT" --startup-project "$STARTUP" --prefix-output)
}

pending(){ # daftar migrasi yang belum ada di database $1
  local out
  out="$(ef "$1" migrations list --json)" || { echo "$out" | grep -v '^data:' | tail -5 >&2; return 1; }
  sed -n 's/^data: *//p' <<<"$out" | python3 -I -c '
import json, sys
t = sys.stdin.read(); rows = json.loads(t[t.index("["):])
if not rows or any(r.get("applied") is None for r in rows): sys.exit("status migrasi tidak terbaca")
print("\n".join(r["id"] for r in rows if not r["applied"]))'
}

migrate(){
  local spec; spec="$(service_db)"
  [ -n "$spec" ] || { log "service ini tidak memakai database"; return 0; }
  IFS='|' read -r PROJECT STARTUP CONN_KEY <<<"$spec"
  : "${APP_DIR:?APP_DIR wajib diisi}"

  CONN="$(compose config --format json | SERVICE="$SERVICE" KEY="ConnectionStrings__$CONN_KEY" python3 -I -c '
import json, os, sys
print(json.load(sys.stdin)["services"][os.environ["SERVICE"]]["environment"].get(os.environ["KEY"], ""))')"
  [ -n "$CONN" ] || die "ConnectionStrings__$CONN_KEY tidak ada di compose UAT"
  export SQLCMDSERVER SQLCMDUSER SQLCMDPASSWORD
  SQLCMDSERVER="$(conn_part server)"; SQLCMDUSER="$(conn_part user)"; SQLCMDPASSWORD="$(conn_part password)"
  echo "::add-mask::$SQLCMDPASSWORD"
  DB="$(conn_part database)"
  # Server SQL dipakai bersama aplikasi lain: hanya database pli_* yang boleh disentuh.
  [[ "$DB" =~ ^pli_[a-z]+$ ]] || die "nama database di luar pola pli_*"
  COPY="${DB}_uatdeploytest"

  local todo; todo="$(pending "$DB")" || die "gagal membaca status migrasi"
  if [ -z "$todo" ]; then log "$DB sudah terbaru, tidak ada migrasi"; return 0; fi
  log "$DB: $(wc -l <<<"$todo") migrasi belum dijalankan"; sed 's/^/  - /' <<<"$todo"

  local slot=$(( ${GITHUB_RUN_NUMBER:-0} % BACKUP_SLOTS ))
  log "backup $DB (slot $slot dari $BACKUP_SLOTS), lalu pulihkan ke salinan $COPY"
  trap drop_copy EXIT
  sql <<SQL || die "backup atau restore salinan gagal; database asli tidak diubah"
SET NOCOUNT ON;
USE [$DB];
DECLARE @data nvarchar(260) = (SELECT TOP 1 physical_name FROM sys.database_files WHERE type = 0 ORDER BY file_id);
DECLARE @sep nchar(1) = CASE WHEN CHARINDEX(N'\\', @data) > 0 THEN N'\\' ELSE N'/' END;
DECLARE @dir nvarchar(260) = LEFT(@data, LEN(@data) - CHARINDEX(@sep, REVERSE(@data)) + 1);
DECLARE @free bigint = (SELECT TOP 1 available_bytes / 1073741824 FROM sys.dm_os_volume_stats(DB_ID(), 1));
IF @free < $MIN_FREE_GB THROW 50001, 'Ruang disk server database kurang', 1;
DECLARE @bak nvarchar(400) = @dir + N'${DB}_uatdeploy_$slot.bak';
BACKUP DATABASE [$DB] TO DISK = @bak WITH COPY_ONLY, INIT, FORMAT, COMPRESSION, CHECKSUM;
PRINT 'BACKUP_FILE ' + @bak;
DECLARE @move nvarchar(max) = N'';
SELECT @move += N', MOVE N''' + REPLACE(name, '''', '''''') + N''' TO N''' + @dir + N'${COPY}_' + CAST(file_id AS nvarchar(9)) + CASE type WHEN 1 THEN N'.ldf' ELSE N'.mdf' END + N'''' FROM sys.database_files;
DECLARE @r nvarchar(max) = N'RESTORE DATABASE [$COPY] FROM DISK = @b WITH REPLACE, RECOVERY, CHECKSUM' + @move;
USE [master];
EXEC sp_executesql @r, N'@b nvarchar(400)', @b = @bak;
ALTER DATABASE [$COPY] SET RECOVERY SIMPLE;
SQL

  log "uji migrasi di salinan"
  ef "$COPY" database update | grep -E 'Applying|^error|Error|Msg' || true
  [ -z "$(pending "$COPY")" ] || die "migrasi gagal di salinan; database asli dan aplikasi UAT tidak diubah"
  log "migrasi berhasil di salinan"
  drop_copy; trap - EXIT

  if [ "$DRY_RUN" = true ]; then log "DRY RUN: database asli tidak diubah"; return 0; fi
  log "jalankan migrasi di $DB"
  ef "$DB" database update | grep -E 'Applying|^error|Error|Msg' || true
  [ -z "$(pending "$DB")" ] || die "migrasi $DB gagal di tengah jalan. Aplikasi lama tetap dipakai. Backup: lihat BACKUP_FILE di atas"
  log "migrasi $DB selesai"
}

drop_copy(){
  [[ "${COPY:-}" == pli_*_uatdeploytest ]] || return 0
  sql <<SQL || echo "::warning::salinan $COPY gagal dihapus"
IF DB_ID(N'$COPY') IS NOT NULL BEGIN ALTER DATABASE [$COPY] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$COPY]; END
SQL
}

# --- container ------------------------------------------------------------

pin_image(){ # ganti baris image: milik $SERVICE di semua file compose yang mendefinisikannya
  (cd "$UAT_DIR" && SERVICE="$SERVICE" IMAGE="$1" python3 -I - $COMPOSE_FILES <<'PY'
import os, re, sys
svc, image, hits = os.environ["SERVICE"], os.environ["IMAGE"], 0
for path in sys.argv[1:]:
    lines, in_services, cur, n = open(path, newline="").read().splitlines(True), False, None, 0
    for i, line in enumerate(lines):
        if re.match(r"\S", line) and not line.startswith("#"):
            in_services, cur = line.startswith("services:"), None
        m = re.match(r"  ([A-Za-z0-9_-]+):", line)
        if in_services and m: cur = m.group(1)
        if cur == svc and re.match(r"    image:", line):
            end = line[len(line.rstrip("\r\n")):]
            lines[i] = f'    image: "{image}"{end}'; n += 1
    if n:
        with open(path, "r+", newline="") as f:      # tulis di tempat: izin dan pemilik file tetap
            f.write("".join(lines)); f.truncate()
        hits += n
sys.exit(0 if hits else "baris image untuk service tidak ditemukan")
PY
  )
}

healthy(){
  local cid port code ok=0 end=$((SECONDS + HEALTH_TIMEOUT))
  while [ $SECONDS -lt $end ]; do
    sleep 5
    cid="$(compose ps -q "$SERVICE" 2>/dev/null | head -1)"
    [ -n "$cid" ] || { ok=0; continue; }
    [ "$(docker inspect -f '{{.State.Running}} {{.RestartCount}}' "$cid")" = "true 0" ] || { ok=0; continue; }
    port="$(docker port "$cid" | sed -n 's/.*-> .*:\([0-9]*\)$/\1/p' | head -1)"
    code="$(curl -s -o /dev/null -m 5 -w '%{http_code}' "http://127.0.0.1:$port/health" || true)"
    # Service tanpa /health menjawab 401/404: itu tetap berarti aplikasinya hidup.
    if [ "$code" != 000 ] && [ "$code" -lt 500 ]; then ok=$((ok + 1)); else ok=0; fi
    [ $ok -ge 4 ] && { log "sehat (HTTP $code)"; return 0; }
  done
  return 1
}

switch(){
  : "${NEW_IMAGE:?NEW_IMAGE wajib diisi}"
  docker image inspect "$NEW_IMAGE" >/dev/null || die "image $NEW_IMAGE tidak ada di server"
  local old; old="$(compose config --format json | SERVICE="$SERVICE" python3 -I -c '
import json, os, sys
print(json.load(sys.stdin)["services"][os.environ["SERVICE"]]["image"])')"
  log "image: $old -> $NEW_IMAGE"
  if [ "$DRY_RUN" = true ]; then log "DRY RUN: container tidak diubah"; return 0; fi

  exec 9>"$LOCK_FILE"
  flock -w 600 9 || die "auto-deploy lama sedang berjalan terlalu lama"
  local bk; bk="$UAT_DIR/backups/auto-$SERVICE-$(date -u +%Y%m%dT%H%M%SZ)"
  mkdir -p "$bk"; chmod 700 "$bk"
  (cd "$UAT_DIR" && cp -p $COMPOSE_FILES "$bk/")

  pin_image "$NEW_IMAGE"
  if compose config -q && compose up -d --no-deps "$SERVICE" 9>&- && healthy; then
    log "BERHASIL: $SERVICE memakai $NEW_IMAGE"
    # Simpan 5 image terakhir hasil deploy otomatis untuk rollback; image buatan manual tidak disentuh.
    docker images "plicore-release/$SERVICE" --format '{{.Repository}}:{{.Tag}}' \
      | grep -E ':uat-[0-9a-f]{7,10}$' | tail -n +6 | xargs -r docker rmi >/dev/null 2>&1 || true
    return 0
  fi
  echo "::group::Log $SERVICE yang gagal"; compose logs --no-color --tail 60 "$SERVICE" || true; echo "::endgroup::"
  log "gagal, kembali ke $old"
  local f; for f in $COMPOSE_FILES; do cat "$bk/$f" > "$UAT_DIR/$f"; done
  compose up -d --no-deps "$SERVICE" 9>&- || true
  healthy && die "versi baru tidak sehat; sudah kembali ke $old"
  die "versi baru tidak sehat dan versi lama juga tidak sehat; perlu diperiksa manual"
}

case "${1:-}" in migrate) migrate ;; switch) switch ;; *) die "pakai: migrate | switch" ;; esac
