# Arc8 on AWS - Terraform kit

ECS Fargate (frontend + backend), RDS PostgreSQL 16, EFS, S3, Secrets Manager, ALB + WAF,
one AWS account per environment (AltDigital landing zone, us-east-2).

| Env  | Account      | Deploys from                       | Host                |
|------|--------------|------------------------------------|---------------------|
| dev  | 624606539840 | every push to the `dev` branch     | dev.arc8-mvp.site   |
| test | 904883674541 | Run workflow, from `main`          | test.arc8-mvp.site  |
| uat  | 262370457331 | Run workflow, from `main`          | uat.arc8-mvp.site   |
| prod | 974992035495 | Run workflow, from `main`, review  | app.arc8-mvp.site   |

## Layout

```
terraform/bootstrap/   state bucket arc8-<env>-tfstate-<account> (once per account, local state)
terraform/infra/       edge (ALB, WAF, cert), foundation (SGs, ECR, S3, secrets, logs, cluster),
                       dev IAM roles, data (RDS, EFS, ElastiCache), health-check Lambda
                       state: arc8/<env>/infra.tfstate      settings: envs/<env>.tfvars
terraform/app/         target groups, listener rules, task definitions, ECS services
                       state: arc8/<env>/app.tfstate        settings: envs/<env>.tfvars
scripts/tf.sh          terraform wrapper: checks the account, wires the backend and tfvars
scripts/build-push.sh  build, push to ECR, block on critical findings
scripts/ecs-deploy.sh  migration task def -> run migration -> roll services -> verify
scripts/deploy-dev.sh  build-push + ecs-deploy for dev from your laptop
scripts/arc8-security-check.sh   the dev security check
.github/workflows/deploy-aws.yml  the pipeline     oidc-check.yml  OIDC smoke test
altdigital/arc8-iam-roles.yaml   roles AltDigital creates in test/uat/prod
```

Requirements: Terraform >= 1.11 (S3 native locking, write-only secret values), AWS CLI v2,
Docker, jq. Every resource carries Owner, Application=arc8, DataClassification and
platform-layer=application through the provider's default_tags.

Secrets never enter state or git: the app secret key is generated as an ephemeral value and
written with `secret_string_wo`; the RDS password is managed by RDS (`rds!db-*` secret); the
Claude key is put in by hand from a file.

---

## 1. Dev: move from the CloudFormation stacks to Terraform

Dev today has two CloudFormation stacks, `arc8-dev-endpoints` and `arc8-dev-foundation`, and no
services or data yet. Remove them, then let Terraform build the same things.

```bash
aws sso login --sso-session altdigital && export AWS_PROFILE=arc8-dev AWS_REGION=us-east-2

# a) secrets would otherwise sit in a 7-30 day "pending deletion" state and block Terraform
for s in arc8/dev/app-secret-key arc8/dev/anthropic-api-key; do
  aws secretsmanager delete-secret --secret-id "$s" --force-delete-without-recovery || true
done

# b) the foundation stack (its ECR repos must be empty; delete stray images first if any)
for r in arc8-frontend arc8-backend arc8-valkey; do
  ids=$(aws ecr list-images --repository-name $r --query 'imageIds' --output json 2>/dev/null || echo '[]')
  [ "$ids" != "[]" ] && aws ecr batch-delete-image --repository-name $r --image-ids "$ids" >/dev/null
done
aws cloudformation delete-stack --stack-name arc8-dev-foundation
aws cloudformation wait stack-delete-complete --stack-name arc8-dev-foundation

# c) the documents bucket is retained on stack delete; it is empty, so remove it
aws s3 rb s3://arc8-dev-documents-624606539840 || true

# d) endpoints: dev now has a NAT gateway, so they are optional. Delete to save ~$60/month:
aws cloudformation delete-stack --stack-name arc8-dev-endpoints
```

Check nothing named arc8-dev-* is left: `aws iam list-roles --query "Roles[?starts_with(RoleName,'arc8-dev')].RoleName"`
should be empty (the roles were in the foundation stack).

## 2. Dev: infra from your laptop

Dev infra creates the three dev IAM roles (with PlatformDeveloperBoundary), which the pipeline's
TenantAppDeployer-arc8 role cannot do, so dev infra is always applied from your SSO session.

```bash
chmod +x scripts/*.sh
./scripts/tf.sh bootstrap dev            # creates arc8-dev-tfstate-624606539840
./scripts/tf.sh infra dev plan           # read it
./scripts/tf.sh infra dev apply          # ~15 min, RDS is the slow part
```

Dev reuses the hand-built ALB `arc8-alb`, its WAF and certificate (`create_edge = false`); Terraform
looks up its 443 listener by name. The health-check Lambda stays off (`create_healthcheck = false`)
until dev.arc8-mvp.site points at ECS.

Put the Claude key back (from a file, never on the command line):

```bash
aws secretsmanager put-secret-value --secret-id arc8/dev/anthropic-api-key \
  --secret-string file://$HOME/.secrets/anthropic-dev.txt
```

## 3. Dev: GitHub and the first deploy

1. GitHub -> Settings -> Environments -> **dev**: variable `AWS_ROLE_ARN` =
   `arn:aws:iam::624606539840:role/TenantAppDeployer-arc8`, variable `SKIP_SMOKE` = `true`.
   Deployment branches: selected branches -> `dev`.
2. Repository variable `CPU_ARCH` = `X86_64` (or `ARM64`).
3. Commit the kit to `main` with `[skip ci]` in the message, then create the `dev` branch from `main`
   and push. That push runs: test -> build -> deploy.
   - Run 1 creates the app layer with both services at 0, runs `alembic upgrade head`, then scales
     to 1/1 and checks target health.
4. Look at it before the cutover: the rules are on arc8-alb at priority 30/31, behind the old EC2
   rule (priority 10). Test with
   `curl -sk --resolve dev.arc8-mvp.site:443:<alb-ip> https://dev.arc8-mvp.site/health/ready` or
   temporarily lower the priorities.
5. Cutover: delete the EC2 listener rule (priority 10) on arc8-alb. ECS now serves dev.
   Then set `SKIP_SMOKE` = `false`, set `create_healthcheck = true` in
   `terraform/infra/envs/dev.tfvars`, and `./scripts/tf.sh infra dev apply`.

From then on: **push to `dev` = deploy dev.** `[skip ci]` in a commit message pushes without deploying.
Quick deploy from your laptop instead: `./scripts/deploy-dev.sh`.

## 4. Test, UAT, prod

Before the first run in each account:

1. Fill `REPLACE_*` in `terraform/infra/envs/<env>.tfvars` (VPC, platform-public-a/b,
   platform-private-a/b) - `aws ec2 describe-subnets --filters Name=vpc-id,Values=<vpc> --query 'Subnets[].[SubnetId,Tags[?Key==\`Name\`]|[0].Value]' --output table`.
2. Ask AltDigital to create the roles in `altdigital/arc8-iam-roles.yaml` (arc8-<env>-task-exec,
   -backend-task, -healthcheck) and to confirm TenantAppDeployer-arc8 may read/write
   `arc8-<env>-tfstate-<account>`, pass the arc8-* roles, and create the resources Terraform
   manages (same set the CloudFormation kit used - only the tool changed).
3. GitHub environment **test|uat|prod**: `AWS_ROLE_ARN`, deployment branch `main`; prod also
   gets required reviewers. Raise the Jira change record for test/prod as usual.

First run: Actions -> deploy-aws -> Run workflow -> from `main`, environment, **infra = true**.

- creates the state bucket, then requests the certificate and prints its DNS validation record -
  add that CNAME at GoDaddy while the job waits (up to 60 min);
- plans and applies infra (ALB, WAF, SGs, ECR, S3, secrets, RDS, EFS, health check);
- prints the ALB DNS name -> add the host CNAME at GoDaddy;
- put the Claude key into `arc8/<env>/anthropic-api-key` (step 2 command, that account's profile);
  uat/prod need the BAA-covered Claude org key before any PHI;
- build -> deploy (migration, services). Smoke test is skipped on infra runs.

Later runs: same button, infra = false (or true when tfvars changed).

## Day-2

| Task | Command |
|------|---------|
| See what infra would change | `./scripts/tf.sh infra <env> plan` |
| Roll back the app | re-run the workflow on the older commit, or `SKIP_BUILD=1 IMAGE_TAG=<old sha> ./scripts/deploy-dev.sh` |
| Shell into the backend | `aws ecs execute-command --cluster arc8-dev --task <id> --container backend --interactive --command sh` |
| Logs | `aws logs tail arc8-dev/backend --follow` |
| Migration logs | `aws logs tail arc8-dev/migration --since 30m` |
| Unlock stuck state | `cd terraform/<layer> && terraform force-unlock <id>` (after `tf.sh` init) |

A failed migration stops the deploy and the old revision keeps serving. A failed rollout is rolled
back by the ECS circuit breaker and the job fails.

Note: this kit was written without running `terraform validate` (no Terraform in the authoring
environment). The pipeline's first job runs `terraform fmt -check` and `validate` on all three
roots; run `terraform fmt -recursive terraform` locally once before the first push.
