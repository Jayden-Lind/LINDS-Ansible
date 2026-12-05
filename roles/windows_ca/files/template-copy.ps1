# Make a certificate template that is a copy of a template of Windows, with a
# different minimum key size. Windows compares the minimum key size with the
# size of each key. A template for RSA keys (2048) refuses an elliptic curve
# key (256, 384 or 521), so an elliptic curve key needs a template of its own.
# The copy has the same usages, validity and permissions as the source.
# SupportsShouldProcess: without it, win_powershell does not run the script in
# check mode. The script reads $Ansible.CheckMode itself.
[CmdletBinding(SupportsShouldProcess)]
param([string]$Name, [string]$DisplayName, [string]$Source, [int]$MinimumKeySize)
$ErrorActionPreference = 'Stop'
Import-Module ActiveDirectory
$Ansible.Changed = $false
$check = [bool]$Ansible.CheckMode
$pki = "CN=Public Key Services,CN=Services,$((Get-ADRootDSE).configurationNamingContext)"
$templates = "CN=Certificate Templates,$pki"

$have = Get-ADObject -SearchBase $templates -SearchScope OneLevel -LDAPFilter "(cn=$Name)" -Properties 'msPKI-Minimal-Key-Size', displayName
if ($have) {
    $changes = @()
    if ($have.'msPKI-Minimal-Key-Size' -ne $MinimumKeySize) {
        $changes += "set the minimum key size of $Name to $MinimumKeySize"
        if (-not $check) { Set-ADObject -Identity $have.DistinguishedName -Replace @{ 'msPKI-Minimal-Key-Size' = $MinimumKeySize } }
    }
    if ($have.displayName -ne $DisplayName) {
        $changes += "set the display name of $Name"
        if (-not $check) { Set-ADObject -Identity $have.DistinguishedName -Replace @{ displayName = $DisplayName } }
    }
    if ($changes) { $Ansible.Changed = $true }
    return $changes
}

$Ansible.Changed = $true
if ($check) { return "make the template $Name from $Source" }

# The values that the copy takes from the source.
$copy = 'flags', 'pKIDefaultKeySpec', 'pKIKeyUsage', 'pKIMaxIssuingDepth', 'pKICriticalExtensions', 'pKIExpirationPeriod',
    'pKIOverlapPeriod', 'pKIExtendedKeyUsage', 'pKIDefaultCSPs', 'msPKI-RA-Signature', 'msPKI-Enrollment-Flag',
    'msPKI-Private-Key-Flag', 'msPKI-Certificate-Name-Flag', 'msPKI-Certificate-Application-Policy'
$src = Get-ADObject -Identity "CN=$Source,$templates" -Properties $copy

# Each template has an object identifier below the identifier of the forest,
# and an object in the OID container that holds it. If an earlier run made
# that object and then stopped, use it again.
$oidObject = Get-ADObject -SearchBase "CN=OID,$pki" -SearchScope OneLevel -LDAPFilter '(objectClass=msPKI-Enterprise-Oid)' -Properties displayName, flags, 'msPKI-Cert-Template-OID' |
    Where-Object { $_.displayName -eq $DisplayName -and $_.flags -eq 1 } | Select-Object -First 1
if ($oidObject) {
    $oid = [string]$oidObject.'msPKI-Cert-Template-OID'
} else {
    $forest = (Get-ADObject -Identity "CN=OID,$pki" -Properties 'msPKI-Cert-Template-OID').'msPKI-Cert-Template-OID'
    $oid = '{0}.{1}.{2}' -f $forest, [int](Get-Random -Minimum 1000000 -Maximum 99999999), [int](Get-Random -Minimum 1000000 -Maximum 99999999)
    $oidName = '{0}.{1}' -f [int](Get-Random -Minimum 1000000 -Maximum 99999999), ([guid]::NewGuid().ToString('N').ToUpper())
    New-ADObject -Path "CN=OID,$pki" -Name $oidName -Type 'msPKI-Enterprise-Oid' -OtherAttributes @{
        displayName = $DisplayName; flags = 1; 'msPKI-Cert-Template-OID' = $oid
    }
}

# Schema version 2: the template is not one of the templates of Windows.
$attributes = @{
    displayName = $DisplayName; revision = 100
    'msPKI-Template-Schema-Version' = 2; 'msPKI-Template-Minor-Revision' = 0
    'msPKI-Minimal-Key-Size' = $MinimumKeySize; 'msPKI-Cert-Template-OID' = $oid
}
# New-ADObject takes plain values of the type of the attribute. It refuses a
# value that came through a pipeline, so each value gets a cast.
foreach ($a in $copy) {
    $v = $src.$a
    if ($null -eq $v) { continue }
    if ($v -is [byte[]]) { $attributes[$a] = [byte[]]$v; continue }
    if ($v -is [int]) { $attributes[$a] = [int]$v; continue }
    $items = [string[]]@($v)
    if ($items.Count -eq 1) { $attributes[$a] = $items[0] } elseif ($items.Count -gt 1) { $attributes[$a] = $items }
}
# A template of schema version 2 gives its usages as application policies.
# A template of Windows of version 1 has only the extended key usages.
if (-not $attributes.ContainsKey('msPKI-Certificate-Application-Policy') -and $attributes.ContainsKey('pKIExtendedKeyUsage')) {
    $attributes['msPKI-Certificate-Application-Policy'] = $attributes['pKIExtendedKeyUsage']
}
New-ADObject -Path $templates -Name $Name -Type pKICertificateTemplate -OtherAttributes $attributes

# Who may enrol: the same accounts as for the source.
Set-Acl -Path "AD:CN=$Name,$templates" -AclObject (Get-Acl -Path "AD:CN=$Source,$templates")
"made the template $Name from $Source, minimum key size $MinimumKeySize"
