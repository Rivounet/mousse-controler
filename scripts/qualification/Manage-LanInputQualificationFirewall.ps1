[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Install', 'Status', 'Remove')]
    [string]$Action,
    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._ -]{0,127}$')]
    [string]$RuleName = 'MousseControler-LanInput-Qualification',
    [string]$LocalAddress = '192.168.1.32',
    [string]$RemoteAddress = '192.168.1.23',
    [ValidateRange(1, 65535)]
    [int]$LocalPort = 8765
)

$ErrorActionPreference = 'Stop'

function Assert-QualificationIPv4([string]$Value, [string]$Label) {
    $parsed = $null
    if (-not [Net.IPAddress]::TryParse($Value, [ref]$parsed) -or
            $parsed.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork -or
            $parsed.Equals([Net.IPAddress]::Any) -or
            $parsed.Equals([Net.IPAddress]::Loopback) -or
            $parsed.IsIPv6Multicast) {
        throw "$Label must be one explicit, non-loopback IPv4 address"
    }
}

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Assert-SingleValue($Actual, [string]$Expected, [string]$Label) {
    $values = @($Actual)
    if ($values.Count -ne 1 -or [string]$values[0] -cne $Expected) {
        throw "Refusing to manage a firewall rule with unexpected $Label"
    }
}

function Get-ManagedQualificationFirewallRule {
    $rules = @(Get-NetFirewallRule -PolicyStore PersistentStore `
        -DisplayName $RuleName -ErrorAction SilentlyContinue)
    if ($rules.Count -gt 1) {
        throw 'Refusing to manage duplicate qualification firewall rules'
    }
    if ($rules.Count -eq 0) { return $null }

    $rule = $rules[0]
    $ports = @($rule | Get-NetFirewallPortFilter -ErrorAction Stop)
    $addresses = @($rule | Get-NetFirewallAddressFilter -ErrorAction Stop)
    if ($ports.Count -ne 1 -or $addresses.Count -ne 1 -or
            [string]$rule.Direction -cne 'Inbound' -or
            [string]$rule.Action -cne 'Allow' -or
            [string]$rule.Enabled -cne 'True' -or
            [string]$rule.Profile -cne 'Private' -or
            [string]$rule.EdgeTraversalPolicy -cne 'Block' -or
            [string]$ports[0].Protocol -cne 'TCP' -or
            [string]$ports[0].LocalPort -cne [string]$LocalPort -or
            [string]$ports[0].RemotePort -cne 'Any') {
        throw 'Refusing to manage a firewall rule with an unexpected policy'
    }
    Assert-SingleValue $addresses[0].LocalAddress $LocalAddress 'local address'
    Assert-SingleValue $addresses[0].RemoteAddress $RemoteAddress 'remote address'
    [pscustomobject]@{
        Rule = $rule
        PortFilter = $ports[0]
        AddressFilter = $addresses[0]
    }
}

function Get-QualificationFirewallStatus {
    $managed = Get-ManagedQualificationFirewallRule
    [ordered]@{
        schema = 'mousse-lan-input-firewall-v1'
        rule_name = $RuleName
        present = ($null -ne $managed)
        persistent = ($null -ne $managed)
        profile = 'Private'
        direction = 'Inbound'
        protocol = 'TCP'
        local_address = $LocalAddress
        local_port = $LocalPort
        remote_address = $RemoteAddress
        elevated = (Test-IsAdministrator)
    }
}

Assert-QualificationIPv4 $LocalAddress 'LocalAddress'
Assert-QualificationIPv4 $RemoteAddress 'RemoteAddress'
if ($LocalAddress -ceq $RemoteAddress) {
    throw 'Qualification firewall endpoints must be distinct'
}

switch ($Action) {
    'Install' {
        $existing = Get-ManagedQualificationFirewallRule
        if (-not $existing) {
            if (-not (Test-IsAdministrator)) {
                throw 'Firewall installation requires an elevated administrator token'
            }
            New-NetFirewallRule -PolicyStore PersistentStore `
                -DisplayName $RuleName `
                -Description 'MousseControler LAN input qualification: DESKTOP-NPIHO8K to mini-pc-backend HTTPS endpoint' `
                -Direction Inbound -Action Allow -Enabled True -Profile Private `
                -Protocol TCP -LocalAddress $LocalAddress -LocalPort $LocalPort `
                -RemoteAddress $RemoteAddress -RemotePort Any `
                -EdgeTraversalPolicy Block | Out-Null
        }
        Get-QualificationFirewallStatus | ConvertTo-Json -Depth 4
    }
    'Status' {
        Get-QualificationFirewallStatus | ConvertTo-Json -Depth 4
    }
    'Remove' {
        $existing = Get-ManagedQualificationFirewallRule
        if ($existing) {
            if (-not (Test-IsAdministrator)) {
                throw 'Firewall removal requires an elevated administrator token'
            }
            Remove-NetFirewallRule -PolicyStore PersistentStore `
                -Name $existing.Rule.Name -Confirm:$false
            if (Get-ManagedQualificationFirewallRule) {
                throw 'Qualification firewall rule removal was not durable'
            }
        }
        Get-QualificationFirewallStatus | ConvertTo-Json -Depth 4
    }
}
