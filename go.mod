module zd60935

go 1.25.0

require (
	github.com/gocql/gocql v1.7.0
	github.com/scylladb/scylla-cdc-go v1.2.0
)

require (
	github.com/google/uuid v1.6.0 // indirect
	github.com/klauspost/compress v1.18.1 // indirect
	golang.org/x/sync v0.19.0 // indirect
	gopkg.in/inf.v0 v0.9.1 // indirect
)

replace github.com/gocql/gocql => github.com/scylladb/gocql v1.17.0
