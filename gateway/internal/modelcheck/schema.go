package modelcheck

import (
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path"
	"regexp"
	"sort"
	"strings"
	"time"
)

// SchemaFileSuffix ends the name of a request schema file in the rules
// folder (apps/Aviary/Resources/rules). The file name is the
// schema id and this suffix.
//
// The folder is named "rules" and may hold other rule files
// later, so a schema file carries its own suffix and the loader reads only
// those files.
const SchemaFileSuffix = ".request.json"

// Limits of a schema file (starting values).
const (
	// MaxSchemaFileBytes limits one schema file.
	MaxSchemaFileBytes = 1 << 20
	// MaxSchemaFiles limits the schema files in the rules folder.
	MaxSchemaFiles = 64
	// maxSchemaNameBytes limits a field name, a block type or a tool prefix
	// in a schema file.
	maxSchemaNameBytes = 64
)

var (
	schemaIDRE   = regexp.MustCompile(`^[a-z0-9][a-z0-9-]*$`)
	schemaNameRE = regexp.MustCompile(`^[a-z][a-z0-9_]*$`)
	methodRE     = regexp.MustCompile(`^[A-Z]+$`)
	pathRE       = regexp.MustCompile(`^(/[A-Za-z0-9._-]+)+$`)
)

// The named checks a field may carry. Their logic is code; which field gets
// which check, and every list they read, is data in the schema file.
const (
	checkMessages = "messages"
	checkSystem   = "system"
	checkTools    = "tools"
	// The checks of the OpenAI Responses schema. Their logic is in responses.go.
	checkInput         = "input"
	checkInstructions  = "instructions"
	checkResponseTools = "responses-tools"
	// Bounded shapes for the extra fields of Codex in ChatGPT mode. Their logic and limits are in shapes.go. Each may be on
	// several fields.
	checkCountry      = "country"
	checkShortNames   = "short-names"
	checkScalarObject = "scalar-object"
	checkStringObject = "string-object"
	checkMetadataTree = "metadata-tree"
	checkProgramTree  = "program-tree" // metadata-tree, and no tool name as a value
)

// The sections of a schema file that a check reads. A section is required
// when a field uses one of its checks, and refused when no field does, so a
// misspelt check cannot leave a list unread.
var sectionChecks = []struct {
	keys   []string
	checks []string
}{
	{[]string{"contentBlocks", "systemBlocks", "fileReferences"}, []string{checkMessages, checkSystem}},
	{[]string{"tools"}, []string{checkTools}},
	{[]string{"input"}, []string{checkInput}},
	{[]string{"responsesTools"}, []string{checkResponseTools}},
}

// fieldSpec is one allowed top-level field.
type fieldSpec struct {
	types    []kind // empty: any type
	required bool
	items    kind
	hasItems bool
	check    string
	name     string // the field's name, for a result without a copy
	// Of a metadata-tree object: members are the only members it may hold,
	// each a scalar; denied are names it may not hold, normalized (names.go).
	members map[string]bool
	denied  map[string]bool
}

// Schema is one endpoint's request schema, loaded from its file.
type Schema struct {
	ID        string
	CheckedOn string
	Method    string
	Path      string

	fieldOrder     []string
	fields         map[string]fieldSpec
	deniedFields   map[string]bool
	blocksAllowed  map[string]bool
	blocksDenied   map[string]bool
	systemBlocks   map[string]bool
	fileSourceType map[string]bool
	fileKeys       []string
	fileKeyIndex   map[string]int // place of each name in fileKeys
	clientTools    map[string]bool
	toolsAllowed   []string
	toolsDenied    []string

	// The lists of the Responses checks (responses.go).
	input         inputSpec
	responseTools responseToolSpec
}

// Set holds every loaded schema. It is not changed after Load, so it is safe
// for concurrent use.
type Set struct {
	schemas map[string]*Schema
}

// LoadDir loads every schema file of the rules folder dir.
func LoadDir(dir string) (*Set, error) {
	return Load(os.DirFS(dir))
}

// Load loads every file named <id>.request.json at the top of fsys and
// validates it strictly. Any error refuses the whole set: the proxy must not
// start with a schema it cannot read.
func Load(fsys fs.FS) (*Set, error) {
	entries, err := fs.ReadDir(fsys, ".")
	if err != nil {
		return nil, fmt.Errorf("modelcheck: read rules folder: %w", err)
	}
	set := &Set{schemas: make(map[string]*Schema)}
	for _, e := range entries {
		name := e.Name()
		if !strings.HasSuffix(name, SchemaFileSuffix) {
			continue
		}
		if !e.Type().IsRegular() {
			return nil, fmt.Errorf("modelcheck: %s: not a regular file", name)
		}
		if len(set.schemas) >= MaxSchemaFiles {
			return nil, fmt.Errorf("modelcheck: more than %d schema files", MaxSchemaFiles)
		}
		data, err := readLimited(fsys, name)
		if err != nil {
			return nil, err
		}
		s, err := parseSchema(data)
		if err != nil {
			return nil, fmt.Errorf("modelcheck: %s: %w", name, err)
		}
		if s.ID+SchemaFileSuffix != name {
			return nil, fmt.Errorf("modelcheck: %s: id %q does not match the file name", name, s.ID)
		}
		set.schemas[s.ID] = s
	}
	if len(set.schemas) == 0 {
		return nil, fmt.Errorf("modelcheck: no *%s file in the rules folder", SchemaFileSuffix)
	}
	return set, nil
}

func readLimited(fsys fs.FS, name string) ([]byte, error) {
	f, err := fsys.Open(name)
	if err != nil {
		return nil, fmt.Errorf("modelcheck: %s: %w", name, err)
	}
	defer func() { _ = f.Close() }()
	buf, err := io.ReadAll(io.LimitReader(f, MaxSchemaFileBytes+1))
	if err != nil {
		return nil, fmt.Errorf("modelcheck: %s: %w", name, err)
	}
	if len(buf) > MaxSchemaFileBytes {
		return nil, fmt.Errorf("modelcheck: %s: larger than %d bytes", name, MaxSchemaFileBytes)
	}
	return buf, nil
}

// Schema returns the schema with the id, or nil.
func (s *Set) Schema(id string) *Schema {
	if s == nil {
		return nil
	}
	return s.schemas[id]
}

// IDs returns the loaded schema ids in order.
func (s *Set) IDs() []string {
	ids := make([]string, 0, len(s.schemas))
	for id := range s.schemas {
		ids = append(ids, id)
	}
	sort.Strings(ids)
	return ids
}

var schemaLimits = parseLimits{
	maxBytes: MaxSchemaFileBytes, maxDepth: 8, maxArray: 1024, maxMembers: 1024,
}

// obj is a strict reader of one JSON object of a schema file: every key must
// be read, so an unknown key is an error.
type obj struct {
	where string
	v     *value
	used  map[string]bool
}

func newObj(where string, v *value) (*obj, error) {
	if v.kind != kindObject {
		return nil, fmt.Errorf("%s: want an object", where)
	}
	return &obj{where: where, v: v, used: make(map[string]bool)}, nil
}

func (o *obj) get(key string, required bool) (*value, error) {
	o.used[key] = true
	v, ok := o.v.field(key)
	if !ok && required {
		return nil, fmt.Errorf("%s.%s: missing", o.where, key)
	}
	return v, nil
}

func (o *obj) str(key string, required bool) (string, error) {
	v, err := o.get(key, required)
	if err != nil || v == nil {
		return "", err
	}
	if v.kind != kindString {
		return "", fmt.Errorf("%s.%s: want a string", o.where, key)
	}
	return v.s, nil
}

func (o *obj) names(key string, required bool) ([]string, error) {
	v, err := o.get(key, required)
	if err != nil || v == nil {
		return nil, err
	}
	return nameList(o.where+"."+key, v)
}

func (o *obj) done() error {
	for _, m := range o.v.obj {
		if !o.used[m.key] {
			return fmt.Errorf("%s: unknown key %q", o.where, m.key)
		}
	}
	return nil
}

// nameList reads a non-empty array of distinct names.
func nameList(where string, v *value) ([]string, error) {
	if v.kind != kindArray || len(v.arr) == 0 {
		return nil, fmt.Errorf("%s: want a non-empty array of names", where)
	}
	out := make([]string, 0, len(v.arr))
	seen := make(map[string]bool)
	for i, it := range v.arr {
		if it.kind != kindString || !validName(it.s) {
			return nil, fmt.Errorf("%s[%d]: want a name of lower case letters, digits and _", where, i)
		}
		if seen[it.s] {
			return nil, fmt.Errorf("%s[%d]: %q listed twice", where, i, it.s)
		}
		seen[it.s] = true
		out = append(out, it.s)
	}
	return out, nil
}

func validName(s string) bool {
	return len(s) <= maxSchemaNameBytes && schemaNameRE.MatchString(s)
}

func toSet(names []string) map[string]bool {
	m := make(map[string]bool, len(names))
	for _, n := range names {
		m[n] = true
	}
	return m
}

func kindByName(s string) (kind, bool) {
	for _, k := range []kind{kindNull, kindBool, kindNumber, kindString, kindArray, kindObject} {
		if k.String() == s {
			return k, true
		}
	}
	return 0, false
}

func parseSchema(data []byte) (*Schema, error) {
	root, err := parse(data, schemaLimits)
	if err != nil {
		var dup *errDuplicateKey
		if errors.As(err, &dup) {
			return nil, fmt.Errorf("duplicate key %q", dup.key)
		}
		return nil, err
	}
	top, err := newObj("schema", &root)
	if err != nil {
		return nil, err
	}
	s := &Schema{fields: make(map[string]fieldSpec)}
	if s.ID, err = top.str("id", true); err != nil {
		return nil, err
	}
	if len(s.ID) > maxSchemaNameBytes || !schemaIDRE.MatchString(s.ID) {
		return nil, fmt.Errorf("schema.id: not in the form of a schema id")
	}
	if s.CheckedOn, err = top.str("checkedOn", true); err != nil {
		return nil, err
	}
	if t, err := time.Parse(time.DateOnly, s.CheckedOn); err != nil || t.Format(time.DateOnly) != s.CheckedOn {
		return nil, fmt.Errorf("schema.checkedOn: want a date YYYY-MM-DD")
	}
	if s.Method, err = top.str("method", true); err != nil {
		return nil, err
	}
	if len(s.Method) > 16 || !methodRE.MatchString(s.Method) {
		return nil, fmt.Errorf("schema.method: want an HTTP method in capitals")
	}
	if s.Path, err = top.str("path", true); err != nil {
		return nil, err
	}
	if len(s.Path) > 1024 || !pathRE.MatchString(s.Path) || strings.Contains(s.Path, "/.") || path.Clean(s.Path) != s.Path {
		return nil, fmt.Errorf("schema.path: want a plain absolute path")
	}
	used, err := s.readFields(top)
	if err != nil {
		return nil, err
	}
	if err := s.readSections(top, used); err != nil {
		return nil, err
	}
	if err := top.done(); err != nil {
		return nil, err
	}
	return s, nil
}

// readSections reads the sections the used checks need and refuses a
// section no field uses.
func (s *Schema) readSections(top *obj, used map[string]bool) error {
	read := map[string]func(*obj) error{
		"contentBlocks":  s.readBlocks,
		"tools":          s.readTools,
		"input":          s.readInput,
		"responsesTools": s.readResponseTools,
	}
	for _, sec := range sectionChecks {
		need := false
		for _, c := range sec.checks {
			need = need || used[c]
		}
		if need {
			if err := read[sec.keys[0]](top); err != nil {
				return err
			}
			continue
		}
		for _, k := range sec.keys {
			if v, _ := top.get(k, false); v != nil {
				return fmt.Errorf("schema.%s: no field uses this section", k)
			}
		}
	}
	return nil
}

// readFields reads the fields and returns the checks they use.
func (s *Schema) readFields(top *obj) (map[string]bool, error) {
	fv, err := top.get("fields", true)
	if err != nil {
		return nil, err
	}
	if fv.kind != kindObject || len(fv.obj) == 0 {
		return nil, fmt.Errorf("schema.fields: want a non-empty object")
	}
	used := map[string]bool{}
	for i := range fv.obj {
		m := &fv.obj[i]
		where := "schema.fields." + m.key
		if !validName(m.key) {
			return nil, fmt.Errorf("schema.fields: %q is not a field name", m.key)
		}
		o, err := newObj(where, &m.val)
		if err != nil {
			return nil, err
		}
		var f fieldSpec
		if tv, _ := o.get("type", false); tv != nil {
			names, err := nameList(where+".type", tv)
			if err != nil {
				return nil, err
			}
			for _, n := range names {
				k, ok := kindByName(n)
				if !ok {
					return nil, fmt.Errorf("%s.type: unknown type %q", where, n)
				}
				f.types = append(f.types, k)
			}
		}
		if rv, _ := o.get("required", false); rv != nil {
			if rv.kind != kindBool {
				return nil, fmt.Errorf("%s.required: want a boolean", where)
			}
			f.required = rv.b
		}
		items, err := o.str("items", false)
		if err != nil {
			return nil, err
		}
		if items != "" {
			k, ok := kindByName(items)
			if !ok {
				return nil, fmt.Errorf("%s.items: unknown type %q", where, items)
			}
			if len(f.types) != 1 || f.types[0] != kindArray {
				return nil, fmt.Errorf("%s.items: only for a field of type array", where)
			}
			f.items, f.hasItems = k, true
		}
		if f.check, err = o.str("check", false); err != nil {
			return nil, err
		}
		switch f.check {
		case "":
		case checkMessages, checkSystem, checkTools, checkInput, checkInstructions, checkResponseTools:
			if used[f.check] {
				return nil, fmt.Errorf("%s.check: %q is on two fields", where, f.check)
			}
			used[f.check] = true
		case checkCountry, checkShortNames, checkScalarObject, checkStringObject, checkMetadataTree, checkProgramTree:
		default:
			return nil, fmt.Errorf("%s.check: unknown check %q", where, f.check)
		}
		members, err := o.names("members", false)
		if err != nil {
			return nil, err
		}
		deniedMembers, err := o.names("deniedMembers", false)
		if err != nil {
			return nil, err
		}
		if len(members)+len(deniedMembers) > 0 {
			if f.check != checkMetadataTree {
				return nil, fmt.Errorf("%s: members and deniedMembers need the check %s", where, checkMetadataTree)
			}
			f.members, f.denied = toSet(members), toSet(normList(deniedMembers))
		}
		if err := o.done(); err != nil {
			return nil, err
		}
		f.name = m.key
		s.fields[m.key] = f
		s.fieldOrder = append(s.fieldOrder, m.key)
	}
	denied, err := top.names("deniedFields", false)
	if err != nil {
		return nil, err
	}
	s.deniedFields = toSet(denied)
	for _, d := range denied {
		if _, ok := s.fields[d]; ok {
			return nil, fmt.Errorf("schema.deniedFields: %q is also an allowed field", d)
		}
	}
	return used, nil
}

func (s *Schema) readBlocks(top *obj) error {
	bv, err := top.get("contentBlocks", true)
	if err != nil {
		return err
	}
	bo, err := newObj("schema.contentBlocks", bv)
	if err != nil {
		return err
	}
	allowed, err := bo.names("allowed", true)
	if err != nil {
		return err
	}
	denied, err := bo.names("denied", false)
	if err != nil {
		return err
	}
	if err := bo.done(); err != nil {
		return err
	}
	s.blocksAllowed, s.blocksDenied = toSet(allowed), toSet(denied)
	for _, d := range denied {
		if s.blocksAllowed[d] {
			return fmt.Errorf("schema.contentBlocks: %q is both allowed and denied", d)
		}
	}
	system, err := top.names("systemBlocks", true)
	if err != nil {
		return err
	}
	s.systemBlocks = toSet(system)
	for _, b := range system {
		if s.blocksDenied[b] {
			return fmt.Errorf("schema.systemBlocks: %q is a denied content block", b)
		}
	}
	fv, err := top.get("fileReferences", true)
	if err != nil {
		return err
	}
	fo, err := newObj("schema.fileReferences", fv)
	if err != nil {
		return err
	}
	src, err := fo.names("sourceTypes", true)
	if err != nil {
		return err
	}
	if s.fileKeys, err = fo.names("keys", true); err != nil {
		return err
	}
	if err := fo.done(); err != nil {
		return err
	}
	s.fileSourceType = toSet(src)
	s.fileKeyIndex = make(map[string]int, len(s.fileKeys))
	for i, k := range s.fileKeys {
		s.fileKeyIndex[k] = i
	}
	return nil
}

func (s *Schema) readTools(top *obj) error {
	tv, err := top.get("tools", true)
	if err != nil {
		return err
	}
	to, err := newObj("schema.tools", tv)
	if err != nil {
		return err
	}
	client, err := to.names("clientTypes", false)
	if err != nil {
		return err
	}
	if s.toolsAllowed, err = to.names("allowedPrefixes", false); err != nil {
		return err
	}
	if s.toolsDenied, err = to.names("deniedPrefixes", false); err != nil {
		return err
	}
	if err := to.done(); err != nil {
		return err
	}
	s.clientTools = toSet(client)
	for _, p := range append(append([]string{}, s.toolsAllowed...), s.toolsDenied...) {
		if !strings.HasSuffix(p, "_") {
			return fmt.Errorf("schema.tools: prefix %q must end with _", p)
		}
	}
	for _, a := range s.toolsAllowed {
		for _, d := range s.toolsDenied {
			if strings.HasPrefix(a, d) || strings.HasPrefix(d, a) {
				return fmt.Errorf("schema.tools: allowed prefix %q overlaps denied prefix %q", a, d)
			}
		}
	}
	return nil
}
