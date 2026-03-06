#!/bin/bash
# Apply instrumentation patches to vendored gocql.
# Called from Makefile with $1 = vendor/github.com/gocql/gocql
set -e

GOCQL_DIR="$1"
if [ -z "$GOCQL_DIR" ] || [ ! -d "$GOCQL_DIR" ]; then
    echo "Usage: $0 <path-to-vendored-gocql>"
    exit 1
fi

CONTROL="$GOCQL_DIR/control.go"
EVENTS="$GOCQL_DIR/events.go"

# ── Patch 1: Make control connection queries visible to QueryObserver ──
echo "  [1/2] Patching control connection observer ($CONTROL)"

if grep -q 'qry\.attempt' "$CONTROL"; then
    echo "    Already patched, skipping."
elif grep -q 'func (c \*controlConn) runQuery' "$CONTROL"; then
    # v1.17.x style: runQuery with ch := c.getConn() + ch.conn.executeQuery
    python3 - "$CONTROL" <<'PYEOF'
import sys
path = sys.argv[1]
with open(path) as f:
    lines = f.readlines()

out = []
in_runQuery = False
patched = False
for i, line in enumerate(lines):
    if 'func (c *controlConn) runQuery' in line:
        in_runQuery = True
    if in_runQuery and not patched:
        if 'ch := c.getConn()' in line:
            out.append(line)
            out.append('\t\tstart := time.Now()\n')
            continue
        if 'iter = ch.conn.executeQuery' in line:
            out.append(line)
            out.append('\t\tend := time.Now()\n')
            continue
        if 'qry.AddAttempts(1, ch.host)' in line:
            out.append('\t\tqry.attempt(c.session.cfg.Keyspace, end, start, iter, ch.host)\n')
            out.append(line)
            patched = True
            in_runQuery = False
            continue
    out.append(line)

with open(path, 'w') as f:
    f.writelines(out)
print(f"    Patched runQuery in {path}")
PYEOF
else
    # older/main style: query method uses withConn directly
    python3 - "$CONTROL" <<'PYEOF'
import sys
path = sys.argv[1]
with open(path) as f:
    content = f.read()

old = '''	for {
		iter = c.withConn(func(conn *Conn) *Iter {
			// we want to keep the query on the control connection
			q.conn = conn
			return conn.executeQuery(context.TODO(), q)
		})'''

new = '''	for {
		start := time.Now()
		var host *HostInfo
		iter = c.withConnHost(func(ch *connHost) *Iter {
			host = ch.host
			// we want to keep the query on the control connection
			q.conn = ch.conn
			return ch.conn.executeQuery(context.TODO(), q)
		})
		end := time.Now()'''

if old in content:
    content = content.replace(old, new, 1)
    # Add attempt call before AddAttempts
    content = content.replace(
        '\t\tq.AddAttempts(1, c.getConn().host)',
        '\t\tq.attempt(c.session.cfg.Keyspace, end, start, iter, host)\n\t\tq.AddAttempts(1, c.getConn().host)',
        1
    )
    with open(path, 'w') as f:
        f.write(content)
    print(f"    Patched query (withConn style) in {path}")
else:
    print(f"    WARNING: Could not find control query function to patch in {path}")
    sys.exit(0)
PYEOF
fi

# ── Patch 2: Log schema change events ──
echo "  [2/2] Patching schema event logging ($EVENTS)"

python3 - "$EVENTS" <<'PYEOF'
import sys
path = sys.argv[1]
with open(path) as f:
    lines = f.readlines()

out = []
for i, line in enumerate(lines):
    # Add log before schemaEvents.debounce
    if 's.schemaEvents.debounce(frame)' in line and 'received SCHEMA_CHANGE' not in (lines[i-1] if i > 0 else ''):
        out.append('\t\ts.logger.Printf("gocql: received SCHEMA_CHANGE event: %v", frame)\n')
    # Add log at start of handleSchemaEvent
    if 'func (s *Session) handleSchemaEvent(frames []frame)' in line:
        out.append(line)
        out.append('\ts.logger.Printf("gocql: handleSchemaEvent: processing batch of %d schema events", len(frames))\n')
        continue
    out.append(line)

with open(path, 'w') as f:
    f.writelines(out)
print(f"    Patched schema event logging in {path}")
PYEOF

echo "  Patches applied."
