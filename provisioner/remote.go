package provisioner

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"sort"
	"strings"

	"github.com/hashicorp/packer-plugin-sdk/packer"
	"github.com/larskroghdk/packer-plugin-windows-optimize/guest"
)

const (
	stderrLimit      = 4096
	guestErrorPrefix = "ERROR: "
)

type exitError struct {
	status  int
	message string
}

func (e *exitError) Error() string {
	text := fmt.Sprintf("command exited with status %d", e.status)
	if e.message != "" {
		text += ": " + e.message
	}
	return text
}

type limitedBuffer struct {
	data []byte
}

func (b *limitedBuffer) Write(p []byte) (int, error) {
	b.data = append(b.data, p[:min(stderrLimit-len(b.data), len(p))]...)
	return len(p), nil
}

type remote struct {
	comm packer.Communicator
	ui   packer.Ui
	dir  string
	seq  int
}

func newRemote(comm packer.Communicator, ui packer.Ui, runID string) *remote {
	return &remote{comm: comm, ui: ui, dir: `C:\Windows\Temp\packer-windows-optimize-` + runID}
}

func (r *remote) path(name string) string { return r.dir + `\` + name }

func powershellCommand(args string) string {
	return `powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass ` + args
}

func (r *remote) install(ctx context.Context) error {
	create := powershellCommand(`-Command "` + privateDirectoryScript(r.dir) + `"`)
	if err := r.exec(ctx, create); err != nil {
		return fmt.Errorf("create guest working directory %s: %w", r.dir, err)
	}
	scripts, err := guest.Scripts()
	if err != nil {
		return err
	}
	names := make([]string, 0, len(scripts))
	for name := range scripts {
		names = append(names, name)
	}
	sort.Strings(names)
	for _, name := range names {
		if err := r.uploadFile(ctx, name, scripts[name]); err != nil {
			return fmt.Errorf("upload %s: %w", name, err)
		}
	}
	return nil
}

func privateDirectoryScript(dir string) string {
	return fmt.Sprintf(`$ErrorActionPreference = 'Stop'; $d = '%s'; $acl = New-Object System.Security.AccessControl.DirectorySecurity; $acl.SetAccessRuleProtection($true, $false); foreach ($id in 'S-1-5-18', 'S-1-5-32-544') { $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(([System.Security.Principal.SecurityIdentifier]$id), 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow'); $acl.AddAccessRule($rule) }; $null = [IO.Directory]::CreateDirectory($d, $acl); $owner = (Get-Acl -LiteralPath $d).GetOwner([System.Security.Principal.SecurityIdentifier]).Value; if ($owner -notin 'S-1-5-18', 'S-1-5-32-544', [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value) { throw ('Guest working directory ' + $d + ' is owned by ' + $owner) }; (New-Object System.IO.DirectoryInfo($d)).SetAccessControl($acl)`, strings.ReplaceAll(dir, "'", "''"))
}

func (r *remote) cleanup(ctx context.Context) error {
	cmd := powershellCommand(fmt.Sprintf(`-Command "$ErrorActionPreference = 'Stop'; $d = '%s'; if (Test-Path -LiteralPath $d) { Remove-Item -LiteralPath $d -Recurse -Force }"`, r.dir))
	return r.exec(ctx, cmd)
}

func (r *remote) exec(ctx context.Context, command string) error {
	return await(ctx, func() error {
		var stderr limitedBuffer
		cmd := &packer.RemoteCmd{Command: command, Stderr: &stderr}
		if err := cmd.RunWithUi(ctx, r.comm, r.ui); err != nil {
			return err
		}
		if code := cmd.ExitStatus(); code != 0 {
			return &exitError{status: code, message: guestError(string(stderr.data))}
		}
		return nil
	})
}

func guestError(stderr string) string {
	for line := range strings.Lines(stderr) {
		if message, ok := strings.CutPrefix(line, guestErrorPrefix); ok {
			return strings.TrimSpace(message)
		}
	}
	return ""
}

func await(ctx context.Context, call func() error) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	done := make(chan error, 1)
	go func() { done <- call() }()
	select {
	case err := <-done:
		return err
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (r *remote) action(ctx context.Context, name string, input any) ([]byte, error) {
	r.seq++
	prefix := fmt.Sprintf("%02d-%s", r.seq, strings.ToLower(name))
	args := fmt.Sprintf(`-File "%s" -Action %s -OutputPath "%s"`, r.path(guest.EntryScript), name, r.path(prefix+"-output.json"))
	if input != nil {
		inputPath, err := r.upload(ctx, prefix+"-input.json", input)
		if err != nil {
			return nil, fmt.Errorf("%s: %w", name, err)
		}
		args += fmt.Sprintf(` -InputPath "%s"`, inputPath)
	}
	if err := r.exec(ctx, powershellCommand(args)); err != nil {
		return nil, fmt.Errorf("guest action %s failed: %w", name, err)
	}
	var out bytes.Buffer
	download := func() error { return r.comm.Download(r.path(prefix+"-output.json"), &out) }
	if err := await(ctx, download); err != nil {
		return nil, fmt.Errorf("%s: download result: %w", name, err)
	}
	return bytes.TrimPrefix(out.Bytes(), []byte("\xef\xbb\xbf")), nil
}

func (r *remote) upload(ctx context.Context, name string, v any) (string, error) {
	data, err := json.Marshal(v)
	if err != nil {
		return "", err
	}
	if err := r.uploadFile(ctx, name, data); err != nil {
		return "", fmt.Errorf("upload %s: %w", name, err)
	}
	return r.path(name), nil
}

func (r *remote) uploadFile(ctx context.Context, name string, data []byte) error {
	return await(ctx, func() error { return r.comm.Upload(r.path(name), bytes.NewReader(data), nil) })
}
