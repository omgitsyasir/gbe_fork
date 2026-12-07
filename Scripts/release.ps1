<#
.SYNOPSIS
  Releases dev as lapis-gbe-v<Version>: fast-forwards main from dev, pushes main and dev, then pushes the tag.

.DESCRIPTION
  Checks that the working tree is clean, that dev is checked out and not behind origin/dev, that main can be
  fast-forwarded to dev, and that the tag does not exist yet. Then it updates main without switching branches, pushes
  main and dev, creates an annotated tag on main and pushes it in a separate `git push`, so GitHub Actions sees a tag
  push event and starts .github/workflows/lapis-gbe-release.yml.

.PARAMETER Version
  MAJOR.MINOR.PATCH, with an optional pre-release suffix (0.1.0, 0.2.0-rc.1). The tag is lapis-gbe-v<Version>.

.PARAMETER DryRun
  Run every check and print the commands that would change anything, without running them.

.PARAMETER Remote
  The remote to release to. Default: origin.

.EXAMPLE
  .\Scripts\release.ps1 -Version 0.1.0 -DryRun
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)]
  [string]$Version,

  [switch]$DryRun,

  [string]$Remote = 'origin'
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Invoke-GitChecked {
  # Runs git and returns its trimmed output; throws when git fails.
  param([Parameter(ValueFromRemainingArguments = $true)][string[]]$GitArgs)
  $ErrorActionPreference = 'Continue' # git writes progress to stderr; only the exit code means failure
  $output = & git @GitArgs 2>&1
  if ($LASTEXITCODE -ne 0) {
    throw "git $($GitArgs -join ' ') failed ($LASTEXITCODE):`n$($output -join "`n")"
  }
  return (($output | ForEach-Object { "$_" }) -join "`n").Trim()
}

function Test-GitCondition {
  # Runs git for its exit code only.
  param([Parameter(ValueFromRemainingArguments = $true)][string[]]$GitArgs)
  $ErrorActionPreference = 'Continue'
  & git @GitArgs *> $null
  return ($LASTEXITCODE -eq 0)
}

function Invoke-ReleaseStep {
  # Runs a git command that changes state, or prints it in a dry run.
  param([Parameter(ValueFromRemainingArguments = $true)][string[]]$GitArgs)
  if ($DryRun) {
    Write-Host "  [dry run] git $($GitArgs -join ' ')" -ForegroundColor Yellow
    return
  }
  Write-Host "  git $($GitArgs -join ' ')"
  $ErrorActionPreference = 'Continue'
  & git @GitArgs
  if ($LASTEXITCODE -ne 0) {
    throw "git $($GitArgs -join ' ') failed ($LASTEXITCODE)"
  }
}

if ($Version -notmatch '^\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?$') {
  throw "Version '$Version' is not MAJOR.MINOR.PATCH[-suffix], for example 0.1.0."
}
$tag = "lapis-gbe-v$Version"

Push-Location (Invoke-GitChecked rev-parse --show-toplevel)
try {

  Write-Host "Checking the repository for $tag$(if ($DryRun) { ' (dry run)' })"

  $branch = Invoke-GitChecked rev-parse --abbrev-ref HEAD
  if ($branch -ne 'dev') {
    throw "Check out dev first (current branch: $branch)."
  }

  $status = Invoke-GitChecked status --porcelain --untracked-files=normal
  if ($status) {
    throw "The working tree is not clean:`n$status"
  }

  # Read-only for the local branches: only remote-tracking refs and tags are updated.
  Invoke-GitChecked fetch --tags --prune $Remote | Out-Null

  foreach ($name in 'dev', 'main') {
    if (-not (Test-GitCondition rev-parse --verify --quiet "refs/remotes/$Remote/$name")) {
      throw "$Remote/$name does not exist."
    }
  }

  if (-not (Test-GitCondition merge-base --is-ancestor "refs/remotes/$Remote/dev" 'refs/heads/dev')) {
    throw "dev is behind or has diverged from $Remote/dev. Pull or rebase first."
  }
  if (-not (Test-GitCondition merge-base --is-ancestor "refs/remotes/$Remote/main" 'refs/heads/dev')) {
    throw "$Remote/main has commits that are not on dev, so main cannot be fast-forwarded. Merge main into dev first."
  }
  if ((Test-GitCondition rev-parse --verify --quiet 'refs/heads/main') -and
      -not (Test-GitCondition merge-base --is-ancestor 'refs/heads/main' 'refs/heads/dev')) {
    throw "Local main has commits that are not on dev. Push or reset it first."
  }

  if (Test-GitCondition rev-parse --verify --quiet "refs/tags/$tag") {
    throw "Tag $tag already exists locally."
  }
  if (Invoke-GitChecked ls-remote --tags $Remote "refs/tags/$tag") {
    throw "Tag $tag already exists on $Remote."
  }

  $devCommit = Invoke-GitChecked rev-parse 'refs/heads/dev'
  $mainBefore = Invoke-GitChecked rev-parse "refs/remotes/$Remote/main"
  $newCommits = Invoke-GitChecked rev-list --count "$mainBefore..$devCommit"

  Write-Host "  dev:        $devCommit"
  Write-Host "  $Remote/main: $mainBefore ($newCommits new commit(s) for main)"
  Write-Host "  tag:        $tag"

  Write-Host 'Fast-forwarding main to dev'
  # Updates refs/heads/main without checking it out; refuses anything but a fast-forward.
  Invoke-ReleaseStep fetch . 'refs/heads/dev:refs/heads/main'

  Write-Host "Pushing main and dev to $Remote"
  Invoke-ReleaseStep push --atomic $Remote 'refs/heads/main:refs/heads/main' 'refs/heads/dev:refs/heads/dev'

  Write-Host "Tagging $tag"
  Invoke-ReleaseStep tag --annotate $tag --message "Lapis GBE $tag" $devCommit

  # Separate push: a tag pushed together with branches can be missed as a tag push event.
  Write-Host "Pushing $tag to $Remote"
  Invoke-ReleaseStep push $Remote "refs/tags/$tag"

  if ($DryRun) {
    Write-Host "Dry run complete. Nothing was changed. Run again without -DryRun to release $tag." -ForegroundColor Green
  } else {
    $url = (Invoke-GitChecked remote get-url $Remote) -replace '\.git$', ''
    Write-Host "Released $tag. The 'Lapis GBE release' workflow builds and publishes it: $url/actions" -ForegroundColor Green
  }
} finally {
  Pop-Location
}
