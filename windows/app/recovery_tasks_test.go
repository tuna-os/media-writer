package main

import "testing"

func TestRecoveryTaskIdentityMatchesOnlyOwnedTask(t *testing.T) {
	expected := recoveryTaskIdentity{
		Name:         "wootc-recovery",
		Executable:   `C:\wootc\install\wootc.exe`,
		Arguments:    "recover --startup",
		Principal:    "SYSTEM",
		PrincipalSID: "S-1-5-18",
		RunLevel:     "Highest",
		Trigger:      "MSFT_TaskBootTrigger",
		ActionCount:  1,
		TriggerCount: 1,
	}

	tests := []struct {
		name   string
		mutate func(*recoveryTaskIdentity)
		want   bool
	}{
		{name: "exact identity", want: true},
		{
			name: "scheduler normalizes case and executable quoting",
			mutate: func(actual *recoveryTaskIdentity) {
				actual.Name = "WOOTC-RECOVERY"
				actual.Executable = `"c:\WOOTC\INSTALL\wootc.exe"`
				actual.Principal = "system"
				actual.RunLevel = "highest"
				actual.Trigger = "msft_taskboottrigger"
			},
			want: true,
		},
		{
			name:   "different executable is foreign",
			mutate: func(actual *recoveryTaskIdentity) { actual.Executable = `C:\Users\Public\wootc.exe` },
		},
		{
			name:   "different arguments are foreign",
			mutate: func(actual *recoveryTaskIdentity) { actual.Arguments = "recover --prompt" },
		},
		{
			name: "different principal is foreign",
			mutate: func(actual *recoveryTaskIdentity) {
				actual.Principal = "BUILTIN\\Users"
				actual.PrincipalSID = "S-1-5-32-545"
			},
		},
		{
			name: "different principal whose SID differs is foreign",
			mutate: func(actual *recoveryTaskIdentity) {
				actual.Principal = "Users"
				actual.PrincipalSID = "S-1-5-32-545"
			},
		},
		{
			name: "principal reported by another name but the same SID is ours",
			mutate: func(actual *recoveryTaskIdentity) {
				actual.Principal = "NT AUTHORITY\\SYSTEM"
				actual.PrincipalSID = "S-1-5-18"
			},
			want: true,
		},
		{
			name: "an unresolved principal name proves nothing",
			mutate: func(actual *recoveryTaskIdentity) {
				actual.Principal = "LocalSystem"
				actual.PrincipalSID = ""
			},
		},
		{
			name:   "different trigger is foreign",
			mutate: func(actual *recoveryTaskIdentity) { actual.Trigger = "MSFT_TaskLogonTrigger" },
		},
		{
			name:   "extra action is foreign",
			mutate: func(actual *recoveryTaskIdentity) { actual.ActionCount = 2 },
		},
		{
			name:   "extra trigger is foreign",
			mutate: func(actual *recoveryTaskIdentity) { actual.TriggerCount = 2 },
		},
	}

	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			actual := expected
			if test.mutate != nil {
				test.mutate(&actual)
			}
			if got := recoveryTaskIdentityMatches(actual, expected); got != test.want {
				t.Errorf("recoveryTaskIdentityMatches() = %v, want %v\nactual: %+v\nexpected: %+v", got, test.want, actual, expected)
			}
		})
	}
}

func TestRecoveryTaskRepairFor(t *testing.T) {
	expected := recoveryTaskIdentity{
		Name:         "wootc-recovery",
		Executable:   `C:\wootc\install\wootc.exe`,
		Arguments:    "recover --startup",
		Principal:    "SYSTEM",
		PrincipalSID: "S-1-5-18",
		RunLevel:     "Highest",
		Trigger:      "MSFT_TaskBootTrigger",
		ActionCount:  1,
		TriggerCount: 1,
	}

	t.Run("absent task is registered", func(t *testing.T) {
		if got := recoveryTaskRepairFor(nil, expected); got != recoveryTaskRepairRegister {
			t.Errorf("recoveryTaskRepairFor(nil) = %v, want %v", got, recoveryTaskRepairRegister)
		}
	})

	tests := []struct {
		name   string
		mutate func(*recoveryTaskIdentity)
		want   recoveryTaskRepair
	}{
		{name: "exact identity needs no repair", want: recoveryTaskRepairNone},
		{
			name: "scheduler normalization needs no repair",
			mutate: func(actual *recoveryTaskIdentity) {
				actual.Executable = `"c:\WOOTC\INSTALL\wootc.exe"`
				actual.Principal = "system"
			},
			want: recoveryTaskRepairNone,
		},
		{
			name: "a task left pointing at a previous package folder is reregistered",
			mutate: func(actual *recoveryTaskIdentity) {
				actual.Executable = `C:\Program Files\WindowsApps\EscapeHatch.EscapeHatch_0.4.0.0_x64__fjygz19jrdjsa\wootc.exe`
			},
			want: recoveryTaskRepairReregister,
		},
		{
			name:   "a task left pointing at a previous state directory is reregistered",
			mutate: func(actual *recoveryTaskIdentity) { actual.Executable = `D:\wootc\install\wootc.exe` },
			want:   recoveryTaskRepairReregister,
		},
		{
			name: "path drift with different arguments is refused",
			mutate: func(actual *recoveryTaskIdentity) {
				actual.Executable = `C:\Users\Public\wootc.exe`
				actual.Arguments = "recover --prompt"
			},
			want: recoveryTaskRepairRefuse,
		},
		{
			name: "path drift with a different principal is refused",
			mutate: func(actual *recoveryTaskIdentity) {
				actual.Executable = `C:\Users\Public\wootc.exe`
				actual.Principal = `BUILTIN\Users`
				actual.PrincipalSID = "S-1-5-32-545"
			},
			want: recoveryTaskRepairRefuse,
		},
		{
			name: "path drift with an extra action is refused",
			mutate: func(actual *recoveryTaskIdentity) {
				actual.Executable = `C:\Users\Public\wootc.exe`
				actual.ActionCount = 2
			},
			want: recoveryTaskRepairRefuse,
		},
		{
			name:   "different arguments alone are refused",
			mutate: func(actual *recoveryTaskIdentity) { actual.Arguments = "recover --prompt" },
			want:   recoveryTaskRepairRefuse,
		},
		{
			name:   "a different trigger alone is refused",
			mutate: func(actual *recoveryTaskIdentity) { actual.Trigger = "MSFT_TaskLogonTrigger" },
			want:   recoveryTaskRepairRefuse,
		},
	}

	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			actual := expected
			if test.mutate != nil {
				test.mutate(&actual)
			}
			if got := recoveryTaskRepairFor(&actual, expected); got != test.want {
				t.Errorf("recoveryTaskRepairFor() = %v, want %v\nactual: %+v\nexpected: %+v", got, test.want, actual, expected)
			}
		})
	}
}
