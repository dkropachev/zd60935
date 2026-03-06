.PHONY: help run cleanup \
       stage1-start-cluster stage2-create-schema stage3-build-tools \
       stage4-start-workloads \
       status logs \
       tail-cdc-log tail-churner-log tail-bench-log \
       set-gocql report

.DEFAULT_GOAL := help

SHELL := /bin/bash
.ONESHELL:
.SHELLFLAGS := -e -o pipefail -c
MAKEFLAGS += --no-print-directory

# ── Configurable variables ────────────────────────────────────
SCYLLA_IMAGE           ?= scylladb/scylla:2025.4.1
CONTAINER_NAME         ?= scylla-zd60935
BENCH_CONTAINER        ?= bench-zd60935
KEYSPACE               ?= ks
BENCH_TABLE            ?= test
TABLE_COUNT            ?= 2000
INITIAL_TABLETS        ?= 1024
BENCH_PARTITION_COUNT  ?= 10000
BENCH_CLUSTERING_ROWS  ?= 10
BENCH_CONCURRENCY      ?= 16
BENCH_DURATION         ?= 3600s
CHURN_RATE             ?= 2
CHURN_INTERVAL         ?=
CHURN_MODE             ?= tables
TABLETS_ENABLED        ?= true
GOCQL_VERSION          ?= v1.17.1
SCYLLA_SMP             ?= 2
SCYLLA_MEM             ?= 2G

# ── Internal ──────────────────────────────────────────────────
CDC_READER_LOG         := .cdc-reader.log
CDC_READER_PID         := .cdc-reader.pid
CHURNER_LOG            := .table-churner.log
CHURNER_PID            := .table-churner.pid

# ══════════════════════════════════════════════════════════════
# Help
# ══════════════════════════════════════════════════════════════

help:
	@echo "ZD60935 — CDC + Tablet Churn Reproducer"
	echo ""
	echo "Usage: make <target> [VAR=value ...]"
	echo ""
	echo "Targets:"
	echo "  run                    Run the full test (all stages)"
	echo "  cleanup                Stop everything and remove containers"
	echo "  status                 Show status of all components"
	echo "  logs                   Show last 20 lines of each log"
	echo "  tail-cdc-log           Follow CDC reader log"
	echo "  tail-churner-log       Follow table churner log"
	echo "  tail-bench-log         Follow scylla-bench log"
	echo ""
	echo "Individual stages:"
	echo "  stage1-start-cluster   Start ScyllaDB container"
	echo "  stage2-create-schema   Create keyspace + $(TABLE_COUNT) tables + CDC table"
	echo "  stage3-build-tools     Build CDC reader and table churner"
	echo "  stage4-start-workloads Start scylla-bench, CDC reader, table churner"
	echo ""
	echo "Variables:"
	echo "  SCYLLA_IMAGE           Docker image              [$(SCYLLA_IMAGE)]"
	echo "  TABLE_COUNT            Filler tables to create   [$(TABLE_COUNT)]"
	echo "  INITIAL_TABLETS        Tablets for bench table   [$(INITIAL_TABLETS)]"
	echo "  BENCH_PARTITION_COUNT  scylla-bench partitions   [$(BENCH_PARTITION_COUNT)]"
	echo "  BENCH_CLUSTERING_ROWS  scylla-bench rows/part    [$(BENCH_CLUSTERING_ROWS)]"
	echo "  BENCH_CONCURRENCY     scylla-bench concurrency   [$(BENCH_CONCURRENCY)]"
	echo "  BENCH_DURATION        scylla-bench duration       [$(BENCH_DURATION)]"
	echo "  CHURN_RATE            Churn operations per sec     [$(CHURN_RATE)]"
	echo "  CHURN_MODE            tables|columns|both|none    [$(CHURN_MODE)]"
	echo "  TABLETS_ENABLED       true|false for bench table  [$(TABLETS_ENABLED)]"
	echo "  GOCQL_VERSION         scylladb/gocql version       [$(GOCQL_VERSION)]"
	echo "  SCYLLA_SMP            ScyllaDB CPU cores          [$(SCYLLA_SMP)]"
	echo "  SCYLLA_MEM            ScyllaDB memory             [$(SCYLLA_MEM)]"
	echo ""
	echo "Driver targets:"
	echo "  set-gocql              Set gocql version, re-vendor, and apply patches"
	echo ""
	echo "Examples:"
	echo "  make set-gocql GOCQL_VERSION=v1.17.1"
	echo "  make set-gocql GOCQL_VERSION=main"
	echo "  make set-gocql GOCQL_VERSION=abc123def"

# ══════════════════════════════════════════════════════════════
# Driver version management
# ══════════════════════════════════════════════════════════════

set-gocql:
	@echo "Setting gocql to github.com/scylladb/gocql@$(GOCQL_VERSION)..."
	rm -rf vendor
	sed -i '/^replace github.com\/gocql\/gocql/d' go.mod
	RESOLVED=$$(go list -m -json "github.com/scylladb/gocql@$(GOCQL_VERSION)" 2>/dev/null | grep '"Version"' | head -1 | sed 's/.*: "//;s/".*//') && \
	echo "  Resolved to: $$RESOLVED" && \
	echo "replace github.com/gocql/gocql => github.com/scylladb/gocql $$RESOLVED" >> go.mod
	go mod tidy
	go mod vendor
	echo "Applying patches..."
	bash patches/apply.sh vendor/github.com/gocql/gocql
	echo "Building to verify..."
	go build ./cmd/cdc-reader
	go build ./cmd/table-churner
	echo "Done. gocql set to $(GOCQL_VERSION)"

# ══════════════════════════════════════════════════════════════
# Main targets
# ══════════════════════════════════════════════════════════════

run: stage1-start-cluster stage2-create-schema stage3-build-tools stage4-start-workloads
	@echo ""
	echo "═══════════════════════════════════════════════════════"
	echo "All components running."
	echo "  make status          — check component status"
	echo "  make logs            — view recent log lines"
	echo "  make tail-cdc-log    — follow CDC reader output"
	echo "  make tail-bench-log  — follow scylla-bench output"
	echo "  make cleanup         — stop everything"
	echo "═══════════════════════════════════════════════════════"

cleanup:
	@echo "Stopping workloads..."
	if [ -f $(CDC_READER_PID) ]; then
	    kill $$(cat $(CDC_READER_PID)) 2>/dev/null || true
	    rm -f $(CDC_READER_PID)
	fi
	if [ -f $(CHURNER_PID) ]; then
	    kill $$(cat $(CHURNER_PID)) 2>/dev/null || true
	    rm -f $(CHURNER_PID)
	fi
	docker rm -f $(BENCH_CONTAINER) 2>/dev/null || true
	echo "Stopping ScyllaDB..."
	docker rm -f $(CONTAINER_NAME) 2>/dev/null || true
	rm -f $(CDC_READER_LOG) $(CHURNER_LOG) .create_tables.cql
	echo "Cleanup complete."

# ══════════════════════════════════════════════════════════════
# Stage 1 — Start ScyllaDB
# ══════════════════════════════════════════════════════════════

stage1-start-cluster:
	@echo "Starting ScyllaDB ($(SCYLLA_IMAGE))..."
	docker rm -f $(CONTAINER_NAME) 2>/dev/null || true
	docker run -d --name $(CONTAINER_NAME) --network=host \
	    $(SCYLLA_IMAGE) \
	    --smp $(SCYLLA_SMP) \
	    --memory $(SCYLLA_MEM) \
	    --overprovisioned 1 \
	    --developer-mode 1 \
	    --listen-address 127.0.0.1 \
	    --rpc-address 127.0.0.1 \
	    --seed-provider-parameters seeds=127.0.0.1 \
	    --api-address 127.0.0.1 \
	    --skip-wait-for-gossip-to-settle 0
	echo "Waiting for ScyllaDB CQL to be ready..."
	for i in $$(seq 1 180); do
	    if docker exec $(CONTAINER_NAME) cqlsh 127.0.0.1 -e "SELECT now() FROM system.local" >/dev/null 2>&1; then
	        echo "ScyllaDB is ready (took $${i}s)"
	        exit 0
	    fi
	    sleep 1
	done
	echo "ERROR: ScyllaDB did not become ready in 180s"
	docker logs --tail 50 $(CONTAINER_NAME)
	exit 1

# ══════════════════════════════════════════════════════════════
# Stage 2 — Create schema
# ══════════════════════════════════════════════════════════════

stage2-create-schema:
	@echo "Creating keyspace '$(KEYSPACE)' (tablets=$(TABLETS_ENABLED))..."
	docker exec $(CONTAINER_NAME) cqlsh 127.0.0.1 -e "\
	    CREATE KEYSPACE IF NOT EXISTS $(KEYSPACE) \
	    WITH REPLICATION = {'class': 'NetworkTopologyStrategy', 'replication_factor': 1} \
	    AND TABLETS = {'enabled': $(TABLETS_ENABLED)};"
	echo "Creating bench table '$(KEYSPACE).$(BENCH_TABLE)' with CDC..."
	if [ "$(TABLETS_ENABLED)" = "true" ]; then \
	    docker exec $(CONTAINER_NAME) cqlsh 127.0.0.1 -e "\
	        CREATE TABLE IF NOT EXISTS $(KEYSPACE).$(BENCH_TABLE) ( \
	            pk bigint, \
	            ck bigint, \
	            v blob, \
	            PRIMARY KEY (pk, ck) \
	        ) WITH cdc = {'enabled': true} \
	          AND tablets = {'min_tablet_count': $(INITIAL_TABLETS)} \
	          AND compression = {};" ; \
	else \
	    docker exec $(CONTAINER_NAME) cqlsh 127.0.0.1 -e "\
	        CREATE TABLE IF NOT EXISTS $(KEYSPACE).$(BENCH_TABLE) ( \
	            pk bigint, \
	            ck bigint, \
	            v blob, \
	            PRIMARY KEY (pk, ck) \
	        ) WITH cdc = {'enabled': true} \
	          AND compression = {};" ; \
	fi
	echo "Generating CQL for $(TABLE_COUNT) filler tables..."
	{
	    for i in $$(seq 1 $(TABLE_COUNT)); do
	        echo "CREATE TABLE IF NOT EXISTS $(KEYSPACE).filler_$${i} (pk int PRIMARY KEY, v text);"
	    done
	} > .create_tables.cql
	echo "Executing $(TABLE_COUNT) CREATE TABLE statements (this will take a while)..."
	docker cp .create_tables.cql $(CONTAINER_NAME):/tmp/create_tables.cql
	docker exec $(CONTAINER_NAME) cqlsh 127.0.0.1 --request-timeout=600 -f /tmp/create_tables.cql
	rm -f .create_tables.cql
	echo "Schema creation complete: keyspace tablets=$(TABLETS_ENABLED), 1 CDC table ($(INITIAL_TABLETS) initial tablets) + $(TABLE_COUNT) filler tables"

# ══════════════════════════════════════════════════════════════
# Stage 3 — Build Go tools
# ══════════════════════════════════════════════════════════════

stage3-build-tools:
	@echo "Resolving Go dependencies..."
	go mod tidy
	echo "Building CDC reader..."
	mkdir -p bin
	go build -o bin/cdc-reader ./cmd/cdc-reader
	echo "Building table churner..."
	go build -o bin/table-churner ./cmd/table-churner
	echo "Tools built: bin/cdc-reader, bin/table-churner"

# ══════════════════════════════════════════════════════════════
# Stage 4 — Start workloads
# ══════════════════════════════════════════════════════════════

stage4-start-workloads:
	@echo "Starting CDC reader ($(KEYSPACE).$(BENCH_TABLE))..."
	nohup ./bin/cdc-reader \
	    -source 127.0.0.1 \
	    -keyspace $(KEYSPACE) \
	    -table $(BENCH_TABLE) \
	    > $(CDC_READER_LOG) 2>&1 &
	echo $$! > $(CDC_READER_PID)
	echo "  PID=$$(cat $(CDC_READER_PID)), log=$(CDC_READER_LOG)"
	sleep 3
	echo "Starting scylla-bench (write mode, duration=$(BENCH_DURATION))..."
	docker rm -f $(BENCH_CONTAINER) 2>/dev/null || true
	docker run -d --network=host --name $(BENCH_CONTAINER) \
	    scylladb/scylla-bench \
	    -nodes 127.0.0.1 \
	    -keyspace $(KEYSPACE) \
	    -table $(BENCH_TABLE) \
	    -workload sequential \
	    -mode write \
	    -partition-count $(BENCH_PARTITION_COUNT) \
	    -clustering-row-count $(BENCH_CLUSTERING_ROWS) \
	    -concurrency $(BENCH_CONCURRENCY) \
	    -iterations 0 \
	    -replication-factor 1 \
	    -duration $(BENCH_DURATION)
	if [ "$(CHURN_MODE)" != "none" ]; then
	    echo "Starting churner (mode=$(CHURN_MODE), interval=$(CHURN_INTERVAL), rate=$(CHURN_RATE)/s)..."
	    nohup ./bin/table-churner \
	        -source 127.0.0.1 \
	        -keyspace $(KEYSPACE) \
	        -table $(BENCH_TABLE) \
	        -rate $(CHURN_RATE) \
	        $(if $(CHURN_INTERVAL),-interval $(CHURN_INTERVAL)) \
	        -mode $(CHURN_MODE) \
	        > $(CHURNER_LOG) 2>&1 &
	    echo $$! > $(CHURNER_PID)
	    echo "  PID=$$(cat $(CHURNER_PID)), log=$(CHURNER_LOG)"
	else
	    echo "Churner disabled (CHURN_MODE=none)"
	fi

# ══════════════════════════════════════════════════════════════
# Utilities
# ══════════════════════════════════════════════════════════════

status:
	@echo "=== ScyllaDB ==="
	docker ps --filter name=^/$(CONTAINER_NAME)$$ --format 'table {{.Names}}\t{{.Status}}' 2>/dev/null || echo "  Not running"
	echo ""
	echo "=== scylla-bench ==="
	docker ps --filter name=^/$(BENCH_CONTAINER)$$ --format 'table {{.Names}}\t{{.Status}}' 2>/dev/null || echo "  Not running"
	echo ""
	echo "=== CDC Reader ==="
	if [ -f $(CDC_READER_PID) ] && kill -0 $$(cat $(CDC_READER_PID)) 2>/dev/null; then
	    echo "  Running (PID $$(cat $(CDC_READER_PID)))"
	    echo "  Log lines: $$(wc -l < $(CDC_READER_LOG) 2>/dev/null || echo 0)"
	else
	    echo "  Not running"
	fi
	echo ""
	echo "=== Table Churner ==="
	if [ -f $(CHURNER_PID) ] && kill -0 $$(cat $(CHURNER_PID)) 2>/dev/null; then
	    echo "  Running (PID $$(cat $(CHURNER_PID)))"
	    echo "  Log lines: $$(wc -l < $(CHURNER_LOG) 2>/dev/null || echo 0)"
	else
	    echo "  Not running"
	fi

logs:
	@echo "=== CDC Reader (last 20 lines) ==="
	tail -20 $(CDC_READER_LOG) 2>/dev/null || echo "  (no log)"
	echo ""
	echo "=== Table Churner (last 20 lines) ==="
	tail -20 $(CHURNER_LOG) 2>/dev/null || echo "  (no log)"
	echo ""
	echo "=== scylla-bench (last 20 lines) ==="
	docker logs --tail 20 $(BENCH_CONTAINER) 2>/dev/null || echo "  (no container)"

report:
	@if [ ! -f $(CDC_READER_LOG) ]; then echo "No CDC reader log found. Run the test first."; exit 1; fi
	echo ""
	echo "══════════════════════════════════════════════════════════════════"
	echo " Report"
	echo "══════════════════════════════════════════════════════════════════"
	echo ""
	STATS_LINE=$$(grep "STATS " $(CDC_READER_LOG) | tail -1) ; \
	SCHEMA=$$(echo "$$STATS_LINE" | sed 's/.*schema_queries=\([0-9]*\).*/\1/') ; \
	CDC=$$(echo "$$STATS_LINE" | sed 's/.*cdc_queries=\([0-9]*\).*/\1/') ; \
	OTHER=$$(echo "$$STATS_LINE" | sed 's/.*other_queries=\([0-9]*\).*/\1/') ; \
	EVENTS=$$(grep -c "received SCHEMA_CHANGE" $(CDC_READER_LOG) || true) ; \
	BATCHES=$$(grep -c "handleSchemaEvent: processing batch" $(CDC_READER_LOG) || true) ; \
	CHURNS=$$(grep -c 'change="CREATED".*object="churn_' $(CHURNER_LOG) || true) ; \
	DROPPED=$$(grep -c "buffer full" $(CDC_READER_LOG) || true) ; \
	echo "  Metric                                 Count" ; \
	echo "  ───────────────────────────────────     ─────────" ; \
	printf "  %-40s %s\n" "Table churns (create+drop)" "$$CHURNS" ; \
	printf "  %-40s %s\n" "SCHEMA_CHANGE events received" "$$EVENTS" ; \
	printf "  %-40s %s\n" "SCHEMA_CHANGE events dropped (buf full)" "$$DROPPED" ; \
	printf "  %-40s %s\n" "Schema refresh batches" "$$BATCHES" ; \
	printf "  %-40s %s\n" "Total schema queries" "$$SCHEMA" ; \
	printf "  %-40s %s\n" "Total CDC queries" "$$CDC" ; \
	printf "  %-40s %s\n" "Other queries" "$$OTHER" ; \
	if [ "$$CDC" -gt 0 ] 2>/dev/null; then \
	    RATIO=$$(echo "scale=1; $$SCHEMA / $$CDC" | bc) ; \
	    printf "  %-40s %s\n" "Schema / CDC ratio" "$$RATIO" ; \
	fi
	echo ""
	echo "  Schema query breakdown:"
	echo "  ───────────────────────────────────     ─────────"
	grep "SCHEMA-QUERY" $(CDC_READER_LOG) \
	    | sed 's/.*rows=[0-9]* //' \
	    | sed 's/ WHERE.*//' \
	    | sort | uniq -c | sort -rn \
	    | while read cnt stmt; do \
	        printf "  %-40s %s\n" "$$stmt" "$$cnt" ; \
	    done
	echo ""
	echo "══════════════════════════════════════════════════════════════════"

tail-cdc-log:
	@tail -f $(CDC_READER_LOG)

tail-churner-log:
	@tail -f $(CHURNER_LOG)

tail-bench-log:
	@docker logs -f $(BENCH_CONTAINER)
