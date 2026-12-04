#!/usr/bin/env bash
# arc8-security-check.sh
# Re-checks every item from the AltDigital daily digest (1 Dec 2026) for the
# Arc8 dev account, plus the ALB/WAF setup that replaced direct access.
#
# Run in AWS CloudShell (us-east-2) or any Linux shell with: aws CLI v2, jq, curl, getent.
# Read-only: it changes nothing.
#
#   bash arc8-security-check.sh            # full report
#   bash arc8-security-check.sh --no-http  # skip the curl/DNS tests
#
# Exit code: 0 = no FAIL, 1 = at least one FAIL, 2 = missing tool / no credentials.

set -uo pipefail

# ---------------------------------------------------------------- settings ---
REGION="${AWS_REGION:-us-east-2}"
INSTANCES=(i-07ca33cf795ecab8d i-0b9a2d6ef8eae38b6 i-096aa120ab7c4d3f2)   # dev, test, runner
DISTRIBUTIONS=(E1684ERMX5J7KC E3J9GEG4XJH75Y E1WYA30AZY8XAN)
ALB_NAME="arc8-alb"
DOMAINS=(dev.arc8-mvp.site test.arc8-mvp.site)
APEX_DOMAIN="arc8-mvp.site"
DIRECT_IPS=(16.59.20.139 3.130.110.51)                                    # old public IPs
CERT_DOMAIN="dev.arc8-mvp.site"
LOOKBACK_HOURS=24
RUN_HTTP=1
[[ "${1:-}" == "--no-http" ]] && RUN_HTTP=0

# ----------------------------------------------------------------- helpers ---
PASS=0; FAIL=0; WARN=0
if [[ -t 1 ]]; then G=$'\e[32m'; R=$'\e[31m'; Y=$'\e[33m'; B=$'\e[1m'; N=$'\e[0m'; else G=""; R=""; Y=""; B=""; N=""; fi
pass()    { printf "  %sPASS%s %s\n" "$G" "$N" "$*"; PASS=$((PASS+1)); }
fail()    { printf "  %sFAIL%s %s\n" "$R" "$N" "$*"; FAIL=$((FAIL+1)); }
warn()    { printf "  %sWARN%s %s\n" "$Y" "$N" "$*"; WARN=$((WARN+1)); }
info()    { printf "  info %s\n" "$*"; }
section() { printf "\n%s== %s ==%s\n" "$B" "$*" "$N"; }

for t in aws jq curl getent; do
  command -v "$t" >/dev/null 2>&1 || { echo "Missing required tool: $t"; exit 2; }
done

ACCOUNT=$(aws sts get-caller-identity --query Account --output text 2>/dev/null) \
  || { echo "No AWS credentials. Run 'aws sso login' (or use CloudShell) first."; exit 2; }
echo "Account ${ACCOUNT}, region ${REGION}, $(date -u '+%Y-%m-%d %H:%M UTC')"

# Instance state cache: dev/test are scheduled off outside 08:00-17:00 IST (guide 4.14).
declare -A STATE NAME
while read -r id st nm; do STATE[$id]=$st; NAME[$id]=$nm; done < <(
  aws ec2 describe-instances --region "$REGION" --instance-ids "${INSTANCES[@]}" \
    --query 'Reservations[].Instances[].[InstanceId,State.Name,Tags[?Key==`Name`]|[0].Value]' --output text 2>/dev/null)

label() { echo "${NAME[$1]:-?} ($1)"; }

# ---------------------------------------------------- 1. HIPAA eligibility ---
section "1. HIPAA eligibility: EC2 Instance Connect -> Session Manager"

START=$(date -u -d "-${LOOKBACK_HOURS} hours" '+%Y-%m-%dT%H:%M:%SZ')
EIC=$(aws cloudtrail lookup-events --region "$REGION" --start-time "$START" \
  --lookup-attributes AttributeKey=EventSource,AttributeValue=ec2-instance-connect.amazonaws.com \
  --query 'Events[].[EventTime,Username,EventName]' --output text 2>/dev/null)
if [[ -z "$EIC" ]]; then
  pass "No EC2 Instance Connect calls in the last ${LOOKBACK_HOURS}h"
else
  fail "EC2 Instance Connect used in the last ${LOOKBACK_HOURS}h (not HIPAA-eligible):"
  echo "$EIC" | sed 's/^/         /'
fi

for i in "${INSTANCES[@]}"; do
  ping=$(aws ssm describe-instance-information --region "$REGION" \
    --filters "Key=InstanceIds,Values=$i" --query 'InstanceInformationList[0].PingStatus' --output text 2>/dev/null)
  if [[ "$ping" == "Online" ]]; then
    pass "Session Manager Online: $(label "$i")"
  elif [[ "${STATE[$i]:-}" == "stopped" ]]; then
    warn "Session Manager $ping: $(label "$i") is stopped (after-hours schedule?)"
  else
    fail "Session Manager not Online ($ping): $(label "$i")"
  fi
done

# ---------------------------------------- 2. Instances reachable from internet ---
section "2. EC2 instances: inbound exposure"

for i in "${INSTANCES[@]}"; do
  inst=$(aws ec2 describe-instances --region "$REGION" --instance-ids "$i" \
    --query 'Reservations[0].Instances[0]' --output json 2>/dev/null)
  [[ -z "$inst" || "$inst" == "null" ]] && { fail "Cannot describe $i"; continue; }

  echo "  -- $(label "$i"), state ${STATE[$i]:-?}"
  pub=$(jq -r '.PublicIpAddress // empty' <<<"$inst")
  [[ -n "$pub" ]] && info "has public IP $pub (still in a public subnet; see improvement 1)"

  sgs=$(jq -r '[.SecurityGroups[].GroupId] | join(",")' <<<"$inst")
  rules=$(aws ec2 describe-security-group-rules --region "$REGION" \
    --filters "Name=group-id,Values=$sgs" --output json 2>/dev/null)

  # Anything open to the whole internet (IPv4 or IPv6), any port
  world=$(jq -r '.SecurityGroupRules[]
      | select(.IsEgress|not)
      | select(.CidrIpv4=="0.0.0.0/0" or .CidrIpv6=="::/0")
      | "\(.GroupId) \(.SecurityGroupRuleId) " +
        (if .IpProtocol=="-1" then "ALL" else "\(.IpProtocol)/\(.FromPort)-\(.ToPort)" end)' <<<"$rules")
  if [[ -z "$world" ]]; then
    pass "No inbound rule open to 0.0.0.0/0 or ::/0"
  else
    fail "Inbound open to the whole internet:"
    echo "$world" | sed 's/^/         /'
  fi

  # SSH from any source at all (guide 4.6: no SSH path)
  ssh=$(jq -r '.SecurityGroupRules[]
      | select(.IsEgress|not)
      | select(.IpProtocol=="-1" or (.IpProtocol=="tcp" and .FromPort <= 22 and .ToPort >= 22))
      | "\(.GroupId) \(.SecurityGroupRuleId) from " +
        (.CidrIpv4 // .CidrIpv6 // .PrefixListId // .ReferencedGroupInfo.GroupId // "?")' <<<"$rules")
  if [[ -z "$ssh" ]]; then
    pass "No port 22 rule from any source"
  else
    warn "Port 22 still allowed (guide 4.6 expects none):"
    echo "$ssh" | sed 's/^/         /'
  fi

  tokens=$(jq -r '.MetadataOptions.HttpTokens // "?"' <<<"$inst")
  [[ "$tokens" == "required" ]] && pass "IMDSv2 required" || warn "IMDSv2 not enforced (HttpTokens=$tokens)"
done

# -------------------------------------------------------- 3. CloudFront WAF ---
section "3. CloudFront distributions: WAF and origin protocol"

for d in "${DISTRIBUTIONS[@]}"; do
  cfg=$(aws cloudfront get-distribution-config --id "$d" --query DistributionConfig --output json 2>/dev/null)
  [[ -z "$cfg" ]] && { fail "Cannot read distribution $d"; continue; }
  if [[ "$(jq -r '.Enabled' <<<"$cfg")" == "false" ]]; then
    pass "$d is disabled (serves no traffic)"; continue
  fi
  acl=$(jq -r '.WebACLId // ""' <<<"$cfg")
  if [[ -n "$acl" ]]; then
    pass "$d has web ACL ${acl##*/webacl/}"
  else
    fail "$d has NO web ACL (WAF)"
  fi
  proto=$(jq -r '[.Origins.Items[].CustomOriginConfig.OriginProtocolPolicy // "s3"] | unique | join(",")' <<<"$cfg")
  [[ "$proto" == *http-only* ]] && warn "$d origin protocol is $proto (unencrypted to origin)" \
                                || pass "$d origin protocol: $proto"
done

# ------------------------------------------------------------- 4. ALB + WAF ---
section "4. Application Load Balancer"

lb=$(aws elbv2 describe-load-balancers --region "$REGION" --names "$ALB_NAME" \
  --query 'LoadBalancers[0]' --output json 2>/dev/null)
ALB_DNS=""
if [[ -z "$lb" || "$lb" == "null" ]]; then
  fail "ALB $ALB_NAME not found"
else
  ALB_ARN=$(jq -r .LoadBalancerArn <<<"$lb"); ALB_DNS=$(jq -r .DNSName <<<"$lb")
  st=$(jq -r .State.Code <<<"$lb"); azs=$(jq -r '[.AvailabilityZones[].ZoneName]|join(",")' <<<"$lb")
  [[ "$st" == "active" ]] && pass "$ALB_NAME active in $azs" || fail "$ALB_NAME state: $st"

  waf=$(aws wafv2 get-web-acl-for-resource --region "$REGION" --resource-arn "$ALB_ARN" \
    --query 'WebACL.Name' --output text 2>/dev/null)
  [[ -n "$waf" && "$waf" != "None" ]] && pass "WAF attached to ALB: $waf" || fail "No WAF on the ALB"

  ls=$(aws elbv2 describe-listeners --region "$REGION" --load-balancer-arn "$ALB_ARN" --output json 2>/dev/null)
  https=$(jq -r '.Listeners[] | select(.Protocol=="HTTPS" and .Port==443) | .SslPolicy' <<<"$ls")
  [[ -n "$https" ]] && pass "HTTPS:443 listener ($https)" || fail "No HTTPS:443 listener"
  redir=$(jq -r '.Listeners[] | select(.Protocol=="HTTP" and .Port==80)
                 | .DefaultActions[0] | select(.Type=="redirect") | .RedirectConfig.Protocol' <<<"$ls")
  [[ "$redir" == "HTTPS" ]] && pass "HTTP:80 redirects to HTTPS" || warn "HTTP:80 does not redirect to HTTPS"

  tgs=$(aws elbv2 describe-target-groups --region "$REGION" --load-balancer-arn "$ALB_ARN" \
    --query 'TargetGroups[].[TargetGroupArn,TargetGroupName]' --output text 2>/dev/null)
  while read -r tg tgname; do
    [[ -z "$tg" ]] && continue
    while read -r tid tstate treason; do
      [[ -z "$tid" ]] && continue
      if [[ "$tstate" == "healthy" ]]; then
        pass "$tgname: $tid healthy"
      elif [[ "${STATE[$tid]:-}" == "stopped" ]]; then
        warn "$tgname: $tid $tstate (instance stopped: after-hours schedule?)"
      else
        fail "$tgname: $tid $tstate ($treason)"
      fi
    done < <(aws elbv2 describe-target-health --region "$REGION" --target-group-arn "$tg" \
      --query 'TargetHealthDescriptions[].[Target.Id,TargetHealth.State,TargetHealth.Reason]' --output text 2>/dev/null)
  done <<<"$tgs"
fi

# ---------------------------------------------------------- 5. Certificate ---
section "5. ACM certificate"

cert=$(aws acm list-certificates --region "$REGION" \
  --query "CertificateSummaryList[?DomainName=='${CERT_DOMAIN}'].CertificateArn | [0]" --output text 2>/dev/null)
if [[ -z "$cert" || "$cert" == "None" ]]; then
  fail "No certificate for $CERT_DOMAIN"
else
  read -r cstatus cexp < <(aws acm describe-certificate --region "$REGION" --certificate-arn "$cert" \
    --query 'Certificate.[Status,NotAfter]' --output text)
  [[ "$cstatus" == "ISSUED" ]] && pass "Certificate $CERT_DOMAIN ISSUED, expires $cexp" \
                              || fail "Certificate $CERT_DOMAIN status $cstatus"
fi

# ------------------------------------------------------ 6. DNS and HTTP path ---
if [[ "$RUN_HTTP" == 1 ]]; then
  section "6. DNS and live traffic"

  ips_of() { getent ahostsv4 "$1" 2>/dev/null | awk '{print $1}' | sort -u; }
  alb_ips=""; [[ -n "$ALB_DNS" ]] && alb_ips=$(ips_of "$ALB_DNS")

  for d in "${DOMAINS[@]}"; do
    dips=$(ips_of "$d")
    if [[ -z "$dips" ]]; then
      fail "$d does not resolve"
    elif [[ -n "$alb_ips" ]] && comm -12 <(echo "$dips") <(echo "$alb_ips") | grep -q .; then
      pass "$d resolves to the ALB"
    else
      fail "$d resolves to $(echo $dips) (not the ALB)"
    fi

    code=$(curl -s -o /dev/null -m 15 -w '%{http_code}' "https://$d/")
    [[ "$code" =~ ^[23] ]] && pass "https://$d/ -> $code" || fail "https://$d/ -> $code"

    wcode=$(curl -s -o /dev/null -m 15 -w '%{http_code}' "https://$d/?id=1%27%20OR%201=1--")
    [[ "$wcode" == "403" ]] && pass "WAF blocks SQLi test on $d (403)" || fail "SQLi test on $d returned $wcode (expected 403)"
  done

  for ip in "${DIRECT_IPS[@]}"; do
    for scheme in http https; do
      c=$(curl -sk -o /dev/null -m 5 -w '%{http_code}' "$scheme://$ip/")
      [[ "$c" == "000" ]] && pass "Direct $scheme://$ip blocked (timeout)" \
                          || fail "Direct $scheme://$ip answered $c (should be unreachable)"
    done
  done

  apex=$(ips_of "$APEX_DOMAIN")
  for ip in "${DIRECT_IPS[@]}"; do
    grep -qx "$ip" <<<"$apex" && warn "$APEX_DOMAIN still points at $ip (closed to direct traffic; delete or forward it)"
  done

  for d in "${DISTRIBUTIONS[@]}"; do
    read -r host en < <(aws cloudfront get-distribution --id "$d" \
      --query 'Distribution.[DomainName,DistributionConfig.Enabled]' --output text 2>/dev/null)
    [[ "$en" == "False" ]] && { info "$host disabled, skipped"; continue; }
    c=$(curl -s -o /dev/null -m 15 -w '%{http_code}' "https://$host/")
    w=$(curl -s -o /dev/null -m 15 -w '%{http_code}' "https://$host/?id=1%27%20OR%201=1--")
    [[ "$w" == "403" ]] && pass "$host -> $c, SQLi test 403" || fail "$host SQLi test returned $w (expected 403)"
  done
fi

# ------------------------------------------------------ 7. Monitoring, cost ---
section "7. Monitoring and cost"

alarms=$(aws cloudwatch describe-alarms --region "$REGION" --state-value ALARM \
  --query 'MetricAlarms[].AlarmName' --output text 2>/dev/null | tr '\t' '\n' | grep -v '^$')
if [[ -z "$alarms" ]]; then
  pass "No CloudWatch alarms in ALARM"
else
  warn "$(wc -l <<<"$alarms") alarm(s) in ALARM:"
  echo "$alarms" | sed 's/^/         /'
fi

nb=$(aws budgets describe-budgets --account-id "$ACCOUNT" --query 'length(Budgets)' --output text 2>/dev/null)
[[ "$nb" =~ ^[1-9] ]] && pass "$nb budget(s) configured" || warn "No budget configured for this account"

# ------------------------------------------ 8. Not checked by the digest ---
section "8. Items the digest does not check"

pab=$(aws s3control get-public-access-block --account-id "$ACCOUNT" \
  --query 'PublicAccessBlockConfiguration.[BlockPublicAcls,IgnorePublicAcls,BlockPublicPolicy,RestrictPublicBuckets]' \
  --output text 2>/dev/null)
[[ "$pab" == $'True\tTrue\tTrue\tTrue' ]] && pass "S3 account-level public access block fully on" \
                                         || warn "S3 account public access block not fully on (${pab:-unreadable})"

open_urls=0
for fn in $(aws lambda list-functions --region "$REGION" --query 'Functions[].FunctionName' --output text 2>/dev/null); do
  auth=$(aws lambda list-function-url-configs --region "$REGION" --function-name "$fn" \
    --query 'FunctionUrlConfigs[].AuthType' --output text 2>/dev/null)
  [[ "$auth" == *NONE* ]] && { fail "Lambda $fn has a public function URL (AuthType NONE)"; open_urls=1; }
done
[[ $open_urls == 0 ]] && pass "No Lambda function URLs with AuthType NONE"

# ----------------------------------------------------------------- summary ---
printf "\n%sSummary:%s %s%d PASS%s, %s%d WARN%s, %s%d FAIL%s\n" "$B" "$N" "$G" "$PASS" "$N" "$Y" "$WARN" "$N" "$R" "$FAIL" "$N"
[[ $FAIL -gt 0 ]] && exit 1 || exit 0
