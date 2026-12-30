#Requires -RunAsAdministrator
<#
Runs our Windows GitHub Actions jobs on this PC, directly and without anyone logged in.
Needs gh, a GitHub account that is an admin of the repos, and a PowerShell window opened as administrator.

  powershell -ExecutionPolicy Bypass -File github-runners.ps1

That sets up the runners that are missing, and leaves the others alone. Add one of these words to:
  update    set all of them up again, to update or repair (stops a job that is running here)
  status    list the runners GitHub knows
  remove    remove this PC's runners (do this before taking the label off a repo)
#>
param([ValidateSet('setup', 'update', 'status', 'remove')][string]$Action = 'setup')
$ErrorActionPreference = 'Stop'

$Label = 'lamassau-runners-windows'  # on the repos that want such a runner, on the runner, and in the workflows
$Owners = 'lnyousif', 'Lamassau'
$Name = "$env:COMPUTERNAME-windows"  # so it can't clash with a Linux runner on the same PC
$Root = 'C:\runners'                 # short, because Unreal's paths are long

function Invoke-Checked { # COMMAND ARGUMENTS..., stops the script when the command fails
    $command, $arguments = $args
    & $command @arguments
    if ($LASTEXITCODE) { throw "$command failed" }
}

# Private only: a pull request to a public repo could run anyone's code here.
function Get-Repos {
    foreach ($owner in $Owners) {
        $found = Invoke-Checked gh repo list $owner --visibility private --no-archived --limit 500 --json 'nameWithOwner,labels'
        ($found | ConvertFrom-Json) | Where-Object { $_.labels.name -contains $Label } | ForEach-Object nameWithOwner
    }
}

function Get-Folder($Repo) { Join-Path $Root ($Repo -replace '/', '-') }

function Get-Token($Repo, $Kind) { # valid for one hour
    Invoke-Checked gh api -X POST "repos/$Repo/actions/runners/$Kind-token" --jq .token
}

function Remove-Runner($Repo) {
    $folder = Get-Folder $Repo
    if (-not (Test-Path $folder)) { return }
    # Also removes the Windows service. It fails when GitHub has already forgotten the runner, which is fine.
    & "$folder\config.cmd" remove --token (Get-Token $Repo remove)
    Remove-Item $folder -Recurse -Force
}

function Add-Runner($Repo, $Zip) {
    $folder = Get-Folder $Repo
    Remove-Runner $Repo
    Expand-Archive $Zip $folder
    Invoke-Checked "$folder\config.cmd" --unattended --replace --url "https://github.com/$Repo" --token (Get-Token $Repo registration) `
        --name $Name --no-default-labels --labels $Label --runasservice
}

# The first time, GitHub asks for one approval in the browser. gh keeps the sign-in in its own storage.
cmd /c 'gh auth token >nul 2>&1'
if ($LASTEXITCODE) { Invoke-Checked gh auth login --hostname github.com --git-protocol ssh --skip-ssh-key --web }

$repos = @(Get-Repos)
if (-not $repos) { throw "No private repo has the label $Label. Add it with: gh label create $Label --repo OWNER/REPO" }

if ($Action -eq 'setup') {
    # .service is written once the Windows service is installed
    $repos, $done = $repos.Where({ -not (Test-Path "$(Get-Folder $_)\.service") }, 'Split')
    $done | ForEach-Object { "$_ is already set up" }
    if (-not $repos) { return }
}

switch ($Action) {
    { $_ -in 'setup', 'update' } {
        $download = Join-Path $env:TEMP "github-runner-$(Get-Random)"
        Invoke-Checked gh release download --repo actions/runner --pattern 'actions-runner-win-x64-*.zip' --dir $download
        foreach ($repo in $repos) { "== $repo"; Add-Runner $repo (Get-Item "$download\*.zip").FullName }
        Remove-Item $download -Recurse
    }
    'status' {
        foreach ($repo in $repos) {
            (Invoke-Checked gh api "repos/$repo/actions/runners?per_page=100" | ConvertFrom-Json).runners |
                Select-Object @{ n = 'repo'; e = { $repo } }, name, status, @{ n = 'labels'; e = { $_.labels.name -join ',' } }
        }
    }
    'remove' { foreach ($repo in $repos) { "== $repo"; Remove-Runner $repo } }
}
