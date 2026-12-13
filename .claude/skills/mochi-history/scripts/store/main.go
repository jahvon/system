// Command store reads and writes imported run records in flow's run-history store.
//
//	store check              verify the store has the record layout this tool writes
//	store apply < records    back up the store, then upsert JSONL records (IDs must start with import-)
//	store list               count imported records per executable
//	store undo               delete every imported record
//
// Layout (flow pkg/store): store.db is a bbolt file; bucket "history" holds one sub-bucket per
// executable ref; each value is a JSON ExecutionRecord keyed by its run ID.
package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"time"

	bolt "go.etcd.io/bbolt"
)

const (
	historyBucket = "history"
	importPrefix  = "import-"
)

// record mirrors the fields of flow's store.ExecutionRecord that imports set.
type record struct {
	ID          string        `json:"id"`
	Ref         string        `json:"ref"`
	StartedAt   time.Time     `json:"startedAt"`
	CompletedAt *time.Time    `json:"completedAt,omitempty"`
	Duration    time.Duration `json:"duration"`
	Status      string        `json:"status,omitempty"`
	ExitCode    int           `json:"exitCode"`
	Error       string        `json:"error,omitempty"`
	Label       string        `json:"label,omitempty"`
	Source      string        `json:"source,omitempty"`
	ClientName  string        `json:"clientName,omitempty"`
	SessionID   string        `json:"sessionId,omitempty"`
	WorkingDir  string        `json:"workingDir,omitempty"`
}

// Every stored record carries these; a store without them has a layout this tool doesn't know.
var requiredKeys = []string{"ref", "startedAt", "duration", "exitCode"}

func defaultPath() string {
	if dir := os.Getenv("FLOW_CACHE_DIR"); dir != "" {
		return filepath.Join(dir, "store.db")
	}
	dir, err := os.UserCacheDir()
	if err != nil {
		fail("no cache directory: %v", err)
	}
	return filepath.Join(dir, "flow", "store.db")
}

func fail(format string, args ...any) {
	fmt.Fprintf(os.Stderr, "error: "+format+"\n", args...)
	os.Exit(1)
}

func open(path string, readOnly bool) *bolt.DB {
	if _, err := os.Stat(path); err != nil {
		fail("no store at %s: %v", path, err)
	}
	db, err := bolt.Open(path, 0o600, &bolt.Options{Timeout: 10 * time.Second, ReadOnly: readOnly})
	if err != nil {
		fail("open %s: %v", path, err)
	}
	return db
}

// check confirms existing records have the expected shape and returns their count.
func check(db *bolt.DB) (int, error) {
	n := 0
	err := db.View(func(tx *bolt.Tx) error {
		h := tx.Bucket([]byte(historyBucket))
		if h == nil {
			return nil // an empty store: flow creates the bucket on its first write too
		}
		return h.ForEachBucket(func(ref []byte) error {
			return h.Bucket(ref).ForEach(func(_, v []byte) error {
				var m map[string]json.RawMessage
				if err := json.Unmarshal(v, &m); err != nil {
					return fmt.Errorf("record under %q is not JSON: %w", ref, err)
				}
				for _, k := range requiredKeys {
					if _, ok := m[k]; !ok {
						return fmt.Errorf("record under %q has no %q; the store layout changed", ref, k)
					}
				}
				n++
				return nil
			})
		})
	})
	return n, err
}

func apply(path string, db *bolt.DB, backupDir string) {
	var recs []record
	sc := bufio.NewScanner(os.Stdin)
	sc.Buffer(make([]byte, 1<<20), 1<<24)
	for sc.Scan() {
		if len(bytes.TrimSpace(sc.Bytes())) == 0 {
			continue
		}
		var r record
		if err := json.Unmarshal(sc.Bytes(), &r); err != nil {
			fail("bad record: %v", err)
		}
		if len(r.ID) <= len(importPrefix) || r.ID[:len(importPrefix)] != importPrefix || r.Ref == "" || r.StartedAt.IsZero() {
			fail("record needs an %s ID, a ref and a start time: %s", importPrefix, sc.Text())
		}
		recs = append(recs, r)
	}
	if err := sc.Err(); err != nil {
		fail("read records: %v", err)
	}

	if err := os.MkdirAll(backupDir, 0o700); err != nil {
		fail("backup dir: %v", err)
	}
	backup := filepath.Join(backupDir, "store-"+time.Now().Format("20060102-150405.000000000")+".db")
	if _, err := os.Stat(backup); err == nil {
		fail("backup %s already exists", backup)
	}
	// CopyFile takes a consistent snapshot inside a read transaction, safe while flow writes.
	if err := db.View(func(tx *bolt.Tx) error { return tx.CopyFile(backup, 0o600) }); err != nil {
		fail("backup: %v", err)
	}
	fmt.Fprintf(os.Stderr, "backed up %s to %s\n", path, backup)

	added, replaced := 0, 0
	err := db.Update(func(tx *bolt.Tx) error {
		h, err := tx.CreateBucketIfNotExists([]byte(historyBucket))
		if err != nil {
			return err
		}
		for _, r := range recs {
			b, err := h.CreateBucketIfNotExists([]byte(r.Ref))
			if err != nil {
				return err
			}
			data, err := json.Marshal(r)
			if err != nil {
				return err
			}
			if b.Get([]byte(r.ID)) != nil {
				replaced++
			} else {
				added++
			}
			if err := b.Put([]byte(r.ID), data); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		fail("write: %v", err)
	}
	fmt.Printf("added %d, replaced %d imported records\n", added, replaced)
}

func list(db *bolt.DB) {
	counts := map[string]int{}
	_ = db.View(func(tx *bolt.Tx) error {
		h := tx.Bucket([]byte(historyBucket))
		if h == nil {
			return nil
		}
		return h.ForEachBucket(func(ref []byte) error {
			c := h.Bucket(ref).Cursor()
			for k, _ := c.Seek([]byte(importPrefix)); k != nil && bytes.HasPrefix(k, []byte(importPrefix)); k, _ = c.Next() {
				counts[string(ref)]++
			}
			return nil
		})
	})
	refs := make([]string, 0, len(counts))
	for r := range counts {
		refs = append(refs, r)
	}
	sort.Slice(refs, func(i, j int) bool { return counts[refs[i]] > counts[refs[j]] })
	total := 0
	for _, r := range refs {
		fmt.Printf("%6d  %s\n", counts[r], r)
		total += counts[r]
	}
	fmt.Printf("%6d  imported records in total\n", total)
}

func undo(db *bolt.DB) {
	removed := 0
	err := db.Update(func(tx *bolt.Tx) error {
		h := tx.Bucket([]byte(historyBucket))
		if h == nil {
			return nil
		}
		var emptied [][]byte
		err := h.ForEachBucket(func(ref []byte) error {
			b := h.Bucket(ref)
			var keys [][]byte
			c := b.Cursor()
			for k, _ := c.Seek([]byte(importPrefix)); k != nil && bytes.HasPrefix(k, []byte(importPrefix)); k, _ = c.Next() {
				keys = append(keys, append([]byte(nil), k...))
			}
			for _, k := range keys {
				if err := b.Delete(k); err != nil {
					return err
				}
				removed++
			}
			if len(keys) > 0 {
				if k, _ := b.Cursor().First(); k == nil {
					emptied = append(emptied, append([]byte(nil), ref...))
				}
			}
			return nil
		})
		if err != nil {
			return err
		}
		// A ref bucket that held only imports goes too, so no executable is left with an empty history
		for _, ref := range emptied {
			if err := h.DeleteBucket(ref); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		fail("undo: %v", err)
	}
	fmt.Printf("removed %d imported records\n", removed)
}

func main() {
	dbPath := flag.String("db", defaultPath(), "flow store path")
	backupDir := flag.String("backup-dir", "", "where apply keeps a copy of the store (default: next to it, in history-backups/)")
	flag.Parse()
	if flag.NArg() != 1 {
		fail("usage: store [--db PATH] check|apply|list|undo")
	}
	mode := flag.Arg(0)
	db := open(*dbPath, mode == "check" || mode == "list")
	defer db.Close()

	n, err := check(db)
	if err != nil {
		fail("%v", err)
	}
	switch mode {
	case "check":
		fmt.Printf("ok: %d records in %s match the expected layout\n", n, *dbPath)
	case "apply":
		dir := *backupDir
		if dir == "" {
			dir = filepath.Join(filepath.Dir(*dbPath), "history-backups")
		}
		apply(*dbPath, db, dir)
	case "list":
		list(db)
	case "undo":
		undo(db)
	default:
		fail("unknown mode %q", mode)
	}
}
