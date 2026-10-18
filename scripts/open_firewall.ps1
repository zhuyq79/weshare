# Run as Administrator. Opens inbound TCP for Home Fileshare and UDP 5353
# for Bonjour/mDNS discovery by the iOS/macOS app.
param(
    [int]$Port = 8443,
    [string]$RuleName = "Home Fileshare"
)

$existing = Get-NetFirewallRule -DisplayName $RuleName -ErrorAction SilentlyContinue
if ($existing) {
    Write-Host "Rule '$RuleName' already exists."
} else {
    New-NetFirewallRule -DisplayName $RuleName `
        -Direction Inbound `
        -Protocol TCP `
        -LocalPort $Port `
        -Action Allow `
        -Profile Private, Domain
    Write-Host "Allowed inbound TCP $Port for profiles Private and Domain."
}

$mdnsName = "$RuleName (Bonjour mDNS)"
$mdns = Get-NetFirewallRule -DisplayName $mdnsName -ErrorAction SilentlyContinue
if ($mdns) {
    Write-Host "Rule '$mdnsName' already exists."
} else {
    New-NetFirewallRule -DisplayName $mdnsName `
        -Direction Inbound `
        -Protocol UDP `
        -LocalPort 5353 `
        -Action Allow `
        -Profile Private, Domain
    Write-Host "Allowed inbound UDP 5353 (mDNS) for profiles Private and Domain."
}
