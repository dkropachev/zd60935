package main

import (
	"flag"
	"fmt"
	"log"
	"os"
	"os/signal"
	"strings"
	"time"

	"github.com/gocql/gocql"
)

func main() {
	var (
		source      string
		keyspace    string
		table       string
		rate        int
		intervalStr string
		mode        string
	)

	flag.StringVar(&source, "source", "127.0.0.1", "ScyllaDB node address")
	flag.StringVar(&keyspace, "keyspace", "ks", "keyspace name")
	flag.StringVar(&table, "table", "test", "target table for column churn (used with -mode columns or both)")
	flag.IntVar(&rate, "rate", 2, "operations per second (ignored if -interval is set)")
	flag.StringVar(&intervalStr, "interval", "", "interval between operations (e.g., 30s, 500ms), overrides -rate")
	flag.StringVar(&mode, "mode", "tables", "churn mode: tables, columns, both")
	flag.Parse()

	mode = strings.ToLower(mode)
	if mode != "tables" && mode != "columns" && mode != "both" {
		log.Fatalf("Invalid mode %q: must be tables, columns, or both", mode)
	}

	cluster := gocql.NewCluster(source)
	session, err := cluster.CreateSession()
	if err != nil {
		log.Fatalf("Failed to connect to ScyllaDB: %v", err)
	}
	defer session.Close()

	sigC := make(chan os.Signal, 1)
	signal.Notify(sigC, os.Interrupt)

	var interval time.Duration
	if intervalStr != "" {
		var err error
		interval, err = time.ParseDuration(intervalStr)
		if err != nil {
			log.Fatalf("Invalid interval %q: %v", intervalStr, err)
		}
	} else {
		interval = time.Second / time.Duration(rate)
	}
	ticker := time.NewTicker(interval)
	defer ticker.Stop()

	tableCounter := 0
	colCounter := 0
	log.Printf("Starting churner: mode=%s interval=%s keyspace=%s table=%s", mode, interval, keyspace, table)

	for {
		select {
		case <-sigC:
			log.Println("Shutting down churner...")
			return
		case <-ticker.C:
			switch mode {
			case "tables":
				churnTable(session, keyspace, &tableCounter)
			case "columns":
				churnColumn(session, keyspace, table, &colCounter)
			case "both":
				churnTable(session, keyspace, &tableCounter)
				churnColumn(session, keyspace, table, &colCounter)
			}
		}
	}
}

func churnTable(session *gocql.Session, keyspace string, counter *int) {
	name := fmt.Sprintf("churn_%d", *counter)

	q := fmt.Sprintf("CREATE TABLE IF NOT EXISTS %s.%s (pk int PRIMARY KEY, v text)", keyspace, name)
	if err := session.Query(q).Exec(); err != nil {
		log.Printf("CREATE TABLE %s failed: %v", name, err)
		*counter++
		return
	}

	q = fmt.Sprintf("DROP TABLE IF EXISTS %s.%s", keyspace, name)
	if err := session.Query(q).Exec(); err != nil {
		log.Printf("DROP TABLE %s failed: %v", name, err)
	}

	*counter++
	if *counter%100 == 0 {
		log.Printf("Table churn: %d create+drop cycles", *counter)
	}
}

func churnColumn(session *gocql.Session, keyspace, table string, counter *int) {
	col := fmt.Sprintf("churn_col_%d", *counter%100)

	q := fmt.Sprintf("ALTER TABLE %s.%s ADD %s int", keyspace, table, col)
	if err := session.Query(q).Exec(); err != nil {
		// Column may already exist from a previous round — that's fine, try drop
		if *counter >= 100 {
			// expected on wrap-around
		} else {
			log.Printf("ADD COLUMN %s failed: %v", col, err)
		}
	}

	q = fmt.Sprintf("ALTER TABLE %s.%s DROP %s", keyspace, table, col)
	if err := session.Query(q).Exec(); err != nil {
		log.Printf("DROP COLUMN %s failed: %v", col, err)
	}

	*counter++
	if *counter%100 == 0 {
		log.Printf("Column churn: %d add+drop cycles on %s.%s", *counter, keyspace, table)
	}
}
