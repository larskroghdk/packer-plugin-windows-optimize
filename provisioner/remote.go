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

// newRemote prepares guest access for one run. The working directory below
// C:\Windows\Temp is unique to runID.
func newRemote(comm packer.Communicator, ui packer.Ui, runID string) *remote {
	return &remote{comm: comm, ui: ui, dir: `C:\Windows\Temp\packer-windows-optimize-` + runID}
}

// path returns the guest path of name in the working directory.
func (r *remote) path(name string) string { return r.dir + `\` + name }

// powershellCommand returns a non-interactive Windows PowerShell command line
// with args appended.
func powershellCommand(args string) string {
	return `powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass ` + args
}

// install creates the private working directory and uploads every guest
// script.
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

// privateDirectoryScript returns PowerShell that creates dir with an ACL
// granting access only to SYSTEM and Administrators. The directory and its ACL
// are created in one call, and an existing directory is accepted only when
// SYSTEM, Administrators or the current user owns it. A non-administrator
// cannot give a directory those owners, so one created in advance to tamper
// with the uploaded scripts is rejected. The ACL is then reapplied. Only the
// access rules are written, which needs no SeSecurityPrivilege.
func privateDirectoryScript(dir string) string {
	return fmt.Sprintf(`$ErrorActionPreference = 'Stop'; $d = '%s'; $acl = New-Object System.Security.AccessControl.DirectorySecurity; $acl.SetAccessRuleProtection($true, $false); foreach ($id in 'S-1-5-18', 'S-1-5-32-544') { $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(([System.Security.Principal.SecurityIdentifier]$id), 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow'); $acl.AddAccessRule($rule) }; $null = [IO.Directory]::CreateDirectory($d, $acl); $owner = (Get-Acl -LiteralPath $d).GetOwner([System.Security.Principal.SecurityIdentifier]).Value; if ($owner -notin 'S-1-5-18', 'S-1-5-32-544', [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value) { throw ('Guest working directory ' + $d + ' is owned by ' + $owner) }; (New-Object System.IO.DirectoryInfo($d)).SetAccessControl($acl)`, strings.ReplaceAll(dir, "'", "''"))
}

// cleanup removes the working directory and everything in it. A directory that
// was never created is not an error.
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

// await runs call and stops waiting for it when ctx ends. Packer's communicator
// can block on a dead connection without observing ctx, so without this a hung
// call would outlast restart_timeout and a cancelled build.
//
// The guest may still finish an abandoned call, because Packer can't stop it.
// That is safe: repeated uploads write the same scripts, every action has its
// own result file, and original values are in the journal before any change.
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

// action runs one guest action. input, when not nil, is uploaded as JSON and
// passed as -InputPath. Each call uses new numbered file names, so results of
// earlier actions are kept for troubleshooting until cleanup.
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

// upload writes v as JSON to name in the working directory.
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

// uploadFile writes data to name in the working directory.
func (r *remote) uploadFile(ctx context.Context, name string, data []byte) error {
	return await(ctx, func() error { return r.comm.Upload(r.path(name), bytes.NewReader(data), nil) })
}
