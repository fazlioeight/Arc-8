# tf.ps1 - Windows PowerShell version of tf.sh. Runs Terraform for one Arc8 environment.
#   .\scripts\tf.ps1 bootstrap dev | .\scripts\tf.ps1 infra dev plan|apply|output
# Put extra Terraform arguments in single quotes, e.g. '-target=aws_acm_certificate.this'.
param([string]$Layer, [string]$TargetEnv, [string]$Action = 'plan')
$Extra = @($args)
$ErrorActionPreference = 'Continue'

function Fail([string]$msg) { Write-Host $msg -ForegroundColor Red; exit 1 }
function Run([string]$exe, [string[]]$argv) {
  & $exe @argv
  if ($LASTEXITCODE -ne 0) { Fail "$exe $($argv -join ' ') failed (exit $LASTEXITCODE)" }
}

if ($Layer -notin 'bootstrap', 'infra', 'app') { Fail 'Usage: .\scripts\tf.ps1 bootstrap|infra|app dev|test|uat|prod [plan|apply|output]' }
$accounts = @{ dev = '624606539840'; test = '904883674541'; uat = '262370457331'; prod = '974992035495' }
if (-not $accounts.ContainsKey($TargetEnv)) { Fail "Unknown environment '$TargetEnv'" }

$root = git rev-parse --show-toplevel
if ($LASTEXITCODE -ne 0) { Fail 'Run this inside the Arc8 git repository.' }
Set-Location $root

if (-not $env:AWS_REGION) { $env:AWS_REGION = 'us-east-2' }
$account = aws sts get-caller-identity --query Account --output text
if ($LASTEXITCODE -ne 0) { Fail 'No AWS credentials. Run aws sso login --sso-session altdigital and set $env:AWS_PROFILE' }
if ($account -ne $accounts[$TargetEnv]) { Fail "Credentials are for $account, but $TargetEnv is $($accounts[$TargetEnv])" }

$stateBucket = "arc8-$TargetEnv-tfstate-$account"
$env:TF_IN_AUTOMATION = '1'
$env:TF_INPUT = '0'

if ($Layer -eq 'bootstrap') {
  aws s3api head-bucket --bucket $stateBucket 2>$null | Out-Null
  if ($LASTEXITCODE -eq 0) { Write-Host "State bucket $stateBucket already exists"; exit 0 }
  Set-Location terraform/bootstrap
  Run terraform @('init', '-input=false')
  Run terraform @('apply', '-input=false', '-auto-approve', "-var=env=$TargetEnv", "-var=account_id=$account")
  Remove-Item -Recurse -Force .terraform, terraform.tfstate*, .terraform.lock.hcl -ErrorAction SilentlyContinue
  Write-Host "Created $stateBucket" -ForegroundColor Green
  exit 0
}

Set-Location "terraform/$Layer"
& terraform init -input=false -reconfigure "-backend-config=bucket=$stateBucket" "-backend-config=key=arc8/$TargetEnv/$Layer.tfstate" "-backend-config=region=$($env:AWS_REGION)" '-backend-config=encrypt=true' '-backend-config=use_lockfile=true' | Out-Null
if ($LASTEXITCODE -ne 0) { Fail 'terraform init failed - run it by hand in this folder to see the error' }

$vars = @("-var-file=envs/$TargetEnv.tfvars")
if ($Layer -eq 'app') { $vars += "-var=state_bucket=$stateBucket" }

switch ($Action) {
  'plan'   { Run terraform (@('plan', '-input=false') + $vars + $Extra) }
  'apply'  {
    if ($Extra.Count -ge 1 -and (Test-Path $Extra[0])) { Run terraform (@('apply', '-input=false', '-auto-approve') + $Extra) }
    else { Run terraform (@('apply', '-input=false', '-auto-approve') + $vars + $Extra) }
  }
  'output' { Run terraform (@('output') + $Extra) }
  default  { Run terraform (@($Action) + $Extra) }
}
