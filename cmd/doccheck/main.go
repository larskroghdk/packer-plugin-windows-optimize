// Command doccheck enforces the Go part of INVARIANTS.md I19: non-test packages
// and the exported types, functions and methods in them need a doc comment, and
// the comment of a symbol starts with its name. Test and generated files are
// skipped.
//
// Usage:
//
//	go run ./cmd/doccheck [dir ...]
package main

import (
	"fmt"
	"go/ast"
	"go/parser"
	"go/token"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strings"
)

// main checks the directories given as arguments, or the current directory,
// and prints every problem. It exits with status 1 when there are problems
// and 2 when a file cannot be read or parsed.
//
// Author: Lars Krogh
// Version: 1.0.0
func main() {
	roots := os.Args[1:]
	if len(roots) == 0 {
		roots = []string{"."}
	}
	problems, err := check(roots)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(2)
	}
	if len(problems) > 0 {
		fmt.Println("Go documentation must follow INVARIANTS.md I19:")
		for _, p := range problems {
			fmt.Println(p)
		}
		os.Exit(1)
	}
}

// check walks roots and checks every Go file that is not a test or generated,
// then reports each package that has no package comment in any of its files.
//
// Returns:
//   - []string: The problems, sorted, as "position: message".
//   - error: A directory cannot be walked or a file cannot be parsed.
//
// Author: Lars Krogh
// Version: 1.0.0
func check(roots []string) ([]string, error) {
	fset := token.NewFileSet()
	var problems []string
	type pkg struct{ dir, name string }
	documented := map[pkg]bool{}
	packages := map[pkg]string{}
	for _, root := range roots {
		err := filepath.WalkDir(root, func(path string, d fs.DirEntry, err error) error {
			if err != nil {
				return err
			}
			if d.IsDir() {
				if d.Name() == ".git" {
					return filepath.SkipDir
				}
				return nil
			}
			if !strings.HasSuffix(path, ".go") || strings.HasSuffix(path, "_test.go") {
				return nil
			}
			file, err := parser.ParseFile(fset, path, nil, parser.ParseComments)
			if err != nil {
				return err
			}
			if ast.IsGenerated(file) {
				return nil
			}
			key := pkg{filepath.Dir(path), file.Name.Name}
			if _, ok := packages[key]; !ok {
				packages[key] = path
			}
			if file.Doc != nil {
				documented[key] = true
			}
			problems = append(problems, checkFile(fset, file)...)
			return nil
		})
		if err != nil {
			return nil, err
		}
	}
	for key, path := range packages {
		if !documented[key] {
			problems = append(problems, fmt.Sprintf("%s: package %s has no package comment", filepath.Dir(path), key.name))
		}
	}
	sort.Strings(problems)
	return problems, nil
}

// checkFile reports the exported types, functions and methods of file without a
// doc comment that starts with their name.
func checkFile(fset *token.FileSet, file *ast.File) []string {
	var problems []string
	check := func(pos token.Pos, name string, doc *ast.CommentGroup) {
		text := strings.TrimPrefix(strings.TrimPrefix(doc.Text(), "A "), "An ")
		if !strings.HasPrefix(text, name+" ") {
			problems = append(problems, fmt.Sprintf("%s: %s needs a doc comment that starts with its name", fset.Position(pos), name))
		}
	}
	for _, decl := range file.Decls {
		switch d := decl.(type) {
		case *ast.FuncDecl:
			if d.Name.IsExported() && exportedReceiver(d) {
				check(d.Pos(), d.Name.Name, d.Doc)
			}
		case *ast.GenDecl:
			for _, spec := range d.Specs {
				ts, ok := spec.(*ast.TypeSpec)
				if !ok || !ts.Name.IsExported() {
					continue
				}
				doc := ts.Doc
				if doc == nil && len(d.Specs) == 1 {
					doc = d.Doc
				}
				check(ts.Pos(), ts.Name.Name, doc)
			}
		}
	}
	return problems
}

// exportedReceiver reports whether d is a function or a method of an exported
// type.
func exportedReceiver(d *ast.FuncDecl) bool {
	if d.Recv == nil {
		return true
	}
	recv := d.Recv.List[0].Type
	if star, ok := recv.(*ast.StarExpr); ok {
		recv = star.X
	}
	ident, ok := recv.(*ast.Ident)
	return ok && ident.IsExported()
}
