#!/bin/sh
# Checks that the engine still builds and works on Linux: builds the image, then follows a
# small feed served beside it and reads, searches, lists and archives its episodes.
# Needs only Docker. Run from anywhere:  DeepCutKit/Docker/check-linux.sh
set -eu

here=$(cd "$(dirname "$0")" && pwd)
image=deepcut-check
server=deepcut-check-feed-$$
www=$(mktemp -d "${TMPDIR:-/tmp}/deepcut-check.XXXXXX")

cleanup() {
    docker rm -f "$server" > /dev/null 2>&1 || true
    # What the tool wrote there is its own user's, so a container takes it away.
    docker run --rm -v "$www":/www busybox rm -rf /www/served /www/dav > /dev/null 2>&1 || true
    rm -rf "$www"
}
trap cleanup EXIT

docker build -q -f "$here/Dockerfile" -t "$image" "$here/.." > /dev/null

cp "$here"/fixture/* "$www"/
# Each begins as an MP3 does, so its name is chosen by its bytes as well as its address.
{ printf 'ID3'; head -c 2045 /dev/urandom; } > "$www/second.mp3"
# Large enough that a capped fetch is held back many times before its end.
{ printf 'ID3'; head -c 8388605 /dev/urandom; } > "$www/first.mp3"
# Audio under a JSON name, as a hostile feed has it: an MP3's tag, then noise.
{ printf 'ID3'; head -c 2997 /dev/urandom; } > "$www/odd.json"
# The smallest PNG there is: one clear pixel.
printf '\211PNG\r\n\032\n\000\000\000\rIHDR\000\000\000\001\000\000\000\001\010\006\000\000\000\037\025\304\211\000\000\000\rIDATx\234c\000\001\000\000\005\000\001\r\n-\264\000\000\000\000IEND\256B`\202' > "$www/cover.png"
# An archive the feed server serves too, to follow the archive's own feed back.
mkdir "$www/served" "$www/dav"
chmod -R a+rX "$www"
chmod a+rwx "$www/served" "$www/dav"

docker run -d --name "$server" -v "$www":/www:ro -v "$www/dav":/dav busybox httpd -f -p 8080 -h /www > /dev/null
# Beside it, audio that trickles: a byte every five seconds, never silent long enough to time out.
docker exec -d "$server" sh -c 'while true; do { printf "HTTP/1.0 200 OK\r\nContent-Type: audio/mpeg\r\nContent-Length: 4096\r\n\r\n"; while printf x; do sleep 5; done; } | nc -l -p 8081 > /dev/null 2>&1; done'

# WebDAV servers that misbehave, each request kept in /dav: one that asks for Basic over
# plain http, one that sends the request to another host, and that other host.
answer() { # port, log, the answer's status line and headers
    docker exec -d "$server" sh -c "while true; do { printf '$3\r\nContent-Length: 0\r\nConnection: close\r\n\r\n'; sleep 1; } | nc -l -p $1 >> /dav/$2 2>&1; done"
}
answer 8082 basic.log 'HTTP/1.0 401 Unauthorized\r\nWWW-Authenticate: Basic realm="dav"'
answer 8083 redirect.log 'HTTP/1.0 302 Found\r\nLocation: http://localhost:8084/dav/'
answer 8084 elsewhere.log 'HTTP/1.0 207 Multi-Status'

# The tool shares the feed server's network, so the feed is at 127.0.0.1 as its links say.
docker run --rm --network "container:$server" -v "$www/served":/served -v "$www/dav":/dav:ro --entrypoint sh "$image" -euc '
feed=http://127.0.0.1:8080/feed.xml
fail() { echo "FAILED: $*" >&2; exit 1; }
has() { printf "%s" "$1" | grep -q -- "$2" || fail "expected “$2” in: $1"; }

has "$(deepcut follow $feed)" "The Check Show: 2 episodes"
episodes=$(deepcut episodes)
has "$episodes" "Second: Quokkas & Others"
has "$episodes" "First"
has "$(deepcut search marsupial)" "Quokkas"
has "$(deepcut refresh)" "unchanged"

deepcut list new Keepers --order added > /dev/null
id=$(deepcut --json search marsupial --show "The Check Show" | grep -o "\"id\" *: *[0-9]*" | head -1 | grep -o "[0-9]*$")
deepcut list add Keepers "id:$id" > /dev/null
has "$(deepcut list Keepers)" "Quokkas"
has "$(deepcut chapters "id:$id")" "Opening"

# The feed says 2048 and 1024 bytes, too small to be believed, so the sizes come from the lengths.
dry=$(deepcut download --followed --dry-run)
has "$dry" "2 episodes to fetch: about 14.4 MB"
has "$dry" "Nothing was fetched"
# (The feed as fetched is there already, kept by the follow.)
[ -z "$(find /archive -name "*.mp3")" ] || fail "a dry run fetched audio"
has "$(deepcut download --list Keepers)" "1 kept, 0 already there, 0 failed"
has "$(deepcut download --followed)" "1 kept, 1 already there, 0 failed"
has "$(deepcut download --followed)" "0 kept, 2 already there, 0 failed"
show="/archive/The Check Show"
for file in show.json cover.png "2025-12-02 Second Quokkas & Others.mp3" "2025-12-02 Second Quokkas & Others.json" \
    "2025-12-02 Second Quokkas & Others.chapters.json" "2025-12-02 Second Quokkas & Others.transcript.vtt" \
    "2025-12-01 First.mp3" "2025-12-01 First.json"; do
    [ -s "$show/$file" ] || { ls -la "$show" >&2; fail "no $file in the archive"; }
done
[ "$(wc -c < "$show/2025-12-02 Second Quokkas & Others.mp3")" -eq 2048 ] || fail "the audio is not what was served"
ls "$show/feed" | grep -q "\.xml$" || fail "the feed as fetched was not kept"
has "$(deepcut search wallaby)" "Quokkas"

if deepcut play First 2> /dev/null; then fail "play should refuse on Linux"; fi

# The loop itself, once round, by its file: the newest one of the show, already here.
printf "# what to keep\nshows:\n  - feed: $feed\n    name: Check   # the one show\n    keep: 1\n" > /data/archive.yaml
has "$(DEEPCUT_INTERVAL=once deepcut-archive)" "0 kept, 1 already there, 0 failed"
printf "shows:\n  - $feed\n" > /data/archive.yaml
has "$(DEEPCUT_DRY_RUN=1 deepcut-archive)" "2 already there"
# The limits of the file. A cap on speed: 8 MB at 2 MB a second is four seconds, and the
# file is whole, none of it lost or repeated. (The open Foundation starts a suspended task
# again from its first byte, so a fetch held back that way never ended: a capped fetch is
# curl’s own here, which reads no faster than the cap.)
printf "max_speed: 2MB\nshows:\n  - $feed\n" > /data/archive.yaml
began=$(date +%s)
has "$(deepcut archive /data/archive.yaml --to /tmp/slow)" "2 kept, 0 already there, 0 failed"
took=$(( $(date +%s) - began ))
[ "$took" -ge 3 ] || fail "a capped fetch took ${took}s, not four"
cmp -s "/tmp/slow/The Check Show/2025-12-01 First.mp3" "/archive/The Check Show/2025-12-01 First.mp3" || fail "the capped fetch is not the file served"
# One a check, an hour that is not now, and more room than there is.
printf "max_per_check: 1\nshows:\n  - $feed\n" > /data/archive.yaml
has "$(deepcut archive /data/archive.yaml --to /tmp/one)" "1 more wait for the next check"
hour=$(date +%H); hour=${hour#0}
printf "hours: $(( (hour + 2) % 24 ))-$(( (hour + 3) % 24 ))\nshows:\n  - $feed\n" > /data/archive.yaml
has "$(deepcut archive /data/archive.yaml --to /tmp/hours)" "outside the hours"
printf "min_free: 900000TB\nshows:\n  - $feed\n" > /data/archive.yaml
has "$(deepcut archive /data/archive.yaml --to /tmp/space)" "would leave less than"
# The archive served back: each show has a feed of what is kept, which is followed here as
# any feed is, and its audio fetched from the archive is the audio the publisher served.
printf "feeds_at: http://127.0.0.1:8080/served\nshows:\n  - $feed\n" > /data/archive.yaml
has "$(deepcut archive /data/archive.yaml --to /served)" "1 feed written, 1 changed"
again=$(deepcut archive /data/archive.yaml --to /served)
has "$again" "1 feed written, 0 changed"
# The served address ends in the secret that guards the archive: only what follows it is said.
case "$again" in *8080/served*) fail "the served address was printed: $again" ;; esac
has "$again" "…/feeds.opml lists them"
grep -q "xmlUrl=\"http://127.0.0.1:8080/served/The%20Check%20Show/feed.xml\"" /served/feeds.opml || fail "the list of feeds lacks the show"
has "$(deepcut follow "http://127.0.0.1:8080/served/The%20Check%20Show/feed.xml")" "The Check Show (Archive): 2 episodes"
has "$(deepcut download "The Check Show (Archive)" --to /tmp/back)" "2 kept, 0 already there, 0 failed"
cmp -s "/tmp/back/The Check Show (Archive)/2025-12-01 First.mp3" "/archive/The Check Show/2025-12-01 First.mp3" || fail "the archive’s feed serves other audio"
[ -s "/tmp/back/The Check Show (Archive)/2025-12-02 Second Quokkas & Others.chapters.json" ] || fail "the archive’s feed lost the chapters"
deepcut unfollow "The Check Show (Archive)" > /dev/null
# A show titled as the list of feeds, audio named .json, and audio that trickles.
hostile=http://127.0.0.1:8080/hostile.xml
has "$(deepcut follow $hostile)" "feeds.opml: 2 episodes"
began=$(date +%s)
out=$(deepcut download feeds.opml --to /tmp/hostile 2>&1) && fail "a trickle should fail: $out"
took=$(( $(date +%s) - began ))
has "$out" "1 kept, 0 already there, 1 failed"
has "$out" "too slowly"
[ "$took" -le 200 ] || fail "the trickle held the download ${took}s"
odd="/tmp/hostile/feeds.opml (Show)/2025-12-03 Odd"
[ "$(wc -c < "$odd.mp3")" -eq 3000 ] && head -c 3 "$odd.mp3" | grep -q ID3 || fail "the misnamed audio was not kept as .mp3"
grep -q "\"sha256\"" "$odd.json" || fail "the record was written over"
[ -z "$(find /tmp/hostile -name "*.part")" ] || fail "a partial file was left"
listed=$(deepcut feeds --at http://127.0.0.1:8080/hidden --to /tmp/hostile)
[ -f /tmp/hostile/feeds.opml ] || fail "the list of feeds is not a file"
case "$listed" in *8080/hidden*) fail "feeds printed the served address" ;; esac
# Held to a cap, the fetch is curl’s own, and so is its floor.
printf "max_speed: 2MB\nshows:\n  - $hostile\n" > /data/archive.yaml
began=$(date +%s)
out=$(deepcut archive /data/archive.yaml --to /tmp/hostile 2>&1) && fail "a capped trickle should fail: $out"
took=$(( $(date +%s) - began ))
has "$out" "1 failed"
[ "$took" -le 200 ] || fail "the capped trickle held the archive ${took}s"
deepcut unfollow feeds.opml > /dev/null
printf "max_speed: 99999999999999999999GB\nshows:\n  - $feed\n" > /data/archive.yaml
if deepcut archive /data/archive.yaml 2> /dev/null; then fail "a size past 64 bits should be refused"; fi
printf "shows:\n  - feed: $feed\n    keep: lots\n" > /data/archive.yaml
if deepcut archive /data/archive.yaml 2> /dev/null; then fail "a file that can’t be read should be refused"; fi
# WebDAV sync: each request answers its own sign-in and redirects here too. Basic asked for
# over plain http is turned down, so the password never travels as it is ...
export DEEPCUT_WEBDAV_USER=reader DEEPCUT_WEBDAV_PASSWORD=secret
out=$(deepcut sync http://127.0.0.1:8082/dav/ 2>&1) && fail "Basic over http should be refused: $out"
has "$out" "https"
grep -qi "PROPFIND" /dav/basic.log || fail "the WebDAV server was never asked"
if grep -qi "^authorization" /dav/basic.log; then fail "the sign-in was sent over http"; fi
# ... and a redirect to another host is not followed.
out=$(deepcut sync http://127.0.0.1:8083/dav/ 2>&1) && fail "a redirect to another host should be refused: $out"
grep -qi "PROPFIND" /dav/redirect.log || fail "the redirecting server was never asked"
[ ! -s /dav/elsewhere.log ] || fail "a redirect to another host was followed"
'
echo "Linux check passed."
