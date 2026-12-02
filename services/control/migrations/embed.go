package migrations

import _ "embed"

//go:embed 001_records.sql
var Initial string
