package main

import (
	"context"
	"flag"
	"fmt"
	"log"
	"os"
	"os/signal"
	"strings"
	"sync/atomic"
	"time"

	"github.com/gocql/gocql"
	scyllacdc "github.com/scylladb/scylla-cdc-go"
)

type queryLogger struct {
	schemaQueries atomic.Int64
	cdcQueries    atomic.Int64
	otherQueries  atomic.Int64
	cdcLatencySum atomic.Int64
	cdcLatencyMax atomic.Int64
}

func (q *queryLogger) ObserveQuery(_ context.Context, o gocql.ObservedQuery) {
	stmt := strings.TrimSpace(o.Statement)
	lower := strings.ToLower(stmt)

	switch {
	case strings.Contains(lower, "system_schema") || strings.Contains(lower, "system.local") || strings.Contains(lower, "system.peers"):
		q.schemaQueries.Add(1)
		dur := o.End.Sub(o.Start).Round(time.Microsecond)
		errStr := ""
		if o.Err != nil {
			errStr = fmt.Sprintf(" err=%v", o.Err)
		}
		log.Printf("SCHEMA-QUERY [%s] rows=%d %s%s", dur, o.Rows, stmt, errStr)
	case strings.Contains(lower, "_scylla_cdc_log"):
		q.cdcQueries.Add(1)
		dur := o.End.Sub(o.Start).Microseconds()
		q.cdcLatencySum.Add(dur)
		for {
			cur := q.cdcLatencyMax.Load()
			if dur <= cur || q.cdcLatencyMax.CompareAndSwap(cur, dur) {
				break
			}
		}
	default:
		q.otherQueries.Add(1)
	}
}

func main() {
	var (
		source   string
		keyspace string
		table    string
	)

	flag.StringVar(&source, "source", "127.0.0.1", "ScyllaDB node address")
	flag.StringVar(&keyspace, "keyspace", "ks", "keyspace name")
	flag.StringVar(&table, "table", "test", "table name")
	flag.Parse()

	observer := &queryLogger{}

	cluster := gocql.NewCluster(source)
	cluster.PoolConfig.HostSelectionPolicy = gocql.TokenAwareHostPolicy(gocql.RoundRobinHostPolicy())
	cluster.QueryObserver = observer
	session, err := cluster.CreateSession()
	if err != nil {
		log.Fatalf("Failed to connect to ScyllaDB: %v", err)
	}
	defer session.Close()

	// Periodic stats reporter
	go func() {
		ticker := time.NewTicker(10 * time.Second)
		defer ticker.Stop()
		for range ticker.C {
			cdcCount := observer.cdcQueries.Load()
			cdcAvg := int64(0)
			if cdcCount > 0 {
				cdcAvg = observer.cdcLatencySum.Load() / cdcCount
			}
			log.Printf("STATS schema_queries=%d cdc_queries=%d other_queries=%d cdc_avg_latency_us=%d cdc_max_latency_us=%d",
				observer.schemaQueries.Load(),
				cdcCount,
				observer.otherQueries.Load(),
				cdcAvg,
				observer.cdcLatencyMax.Load())
		}
	}()

	factory := scyllacdc.MakeChangeConsumerFactoryFromFunc(
		func(ctx context.Context, tableName string, c scyllacdc.Change) error {
			for _, row := range c.Delta {
				fmt.Printf("[%s] op=%s %s\n", tableName, row.GetOperation(), row)
			}
			return nil
		},
	)

	cfg := &scyllacdc.ReaderConfig{
		Session:               session,
		TableNames:            []string{keyspace + "." + table},
		ChangeConsumerFactory: factory,
		Logger:                log.New(os.Stderr, "", log.Ldate|log.Lmicroseconds|log.Lshortfile),
	}

	reader, err := scyllacdc.NewReader(context.Background(), cfg)
	if err != nil {
		log.Fatalf("Failed to create CDC reader: %v", err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	sigC := make(chan os.Signal, 1)
	signal.Notify(sigC, os.Interrupt)
	go func() {
		<-sigC
		log.Println("Shutting down CDC reader...")
		reader.Stop()
	}()

	log.Printf("Starting CDC reader for %s.%s on %s", keyspace, table, source)
	if err := reader.Run(ctx); err != nil {
		log.Fatalf("CDC reader error: %v", err)
	}
}
