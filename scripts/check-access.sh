#!/bin/bash
# Checks, from wherever you run it (run it on your LAPTOP), that every web service is reachable the way a browser
# reaches it: the port answers, TLS works, and the sign-in redirects land on Keycloak at the public address.
#   scripts/check-access.sh [HOST] [path/to/ca.crt]        default HOST 20.164.100.72; with a CA file the certificate
#                                                          is verified, without it the check ignores the local-CA warning
set -u
HOST="${1:-20.164.100.72}"
CA="${2:-}"
curlopt=(-s -m 20 -o /dev/null); [ -n "$CA" ] && curlopt+=(--cacert "$CA") || curlopt+=(-k)
fail=0
row() { printf "%-26s %-6s %-9s %s\n" "$1" "$2" "$3" "$4"; }
row SERVICE PORT RESULT DETAIL

# name:port:path:expect   expect = ok (200/302/401 answers) | kc (sign-in must end on Keycloak) | 401
while IFS=: read -r name port path expect; do
  # 1. does the port answer at all (TCP + TLS)?
  code=$(curl "${curlopt[@]}" -w '%{http_code}' "https://$HOST:$port$path" 2>/dev/null); rc=$?
  if [ "$code" = "000" ] || [ $rc -ne 0 -a $rc -ne 22 ]; then row "$name" "$port" FAIL "no answer (curl exit $rc): port blocked, proxy bound to localhost, or TLS error"; fail=1; continue; fi
  case "$expect" in
    401) [ "$code" = 401 ] && row "$name" "$port" PASS "401 without a token (correct)" || { row "$name" "$port" FAIL "HTTP $code, expected 401"; fail=1; } ;;
    kc)  final=$(curl "${curlopt[@]}" -L -w '%{url_effective}' "https://$HOST:$port$path" 2>/dev/null)
         case "$final" in
           *":8443/realms/hdw/"*|*"/oauth2/"*|*"login"*) 
              case "$final" in *"https://$HOST:8443/"*|*"$HOST:$port"*) row "$name" "$port" PASS "HTTP $code, sign-in reaches Keycloak at the public address" ;;
                *) row "$name" "$port" WARN "HTTP $code, redirects to $(echo "$final" | cut -c1-70)"; fail=1 ;; esac ;;
           *) case "$code" in 502|503|504) row "$name" "$port" FAIL "HTTP $code: the service behind the proxy is down"; fail=1 ;;
                *) row "$name" "$port" WARN "HTTP $code, final URL $(echo "$final" | cut -c1-70)" ;; esac ;;
         esac ;;
    *)   case "$code" in 200|301|302|303|307|401|403) row "$name" "$port" PASS "HTTP $code" ;;
           502|503|504) row "$name" "$port" FAIL "HTTP $code: the service behind the proxy is down"; fail=1 ;;
           *) row "$name" "$port" WARN "HTTP $code" ;; esac ;;
  esac
done <<LIST
Keycloak (sign-in):8443:/realms/hdw:ok
Superset (BI):8444:/:kc
Airflow:8483:/:ok
Grafana:3443:/:ok
JupyterHub:8889:/:kc
MLflow:5443:/:kc
Data API / FHIR:9443:/fhir/Patient:401
LIST
echo
[ $fail -eq 0 ] && echo "All services reachable." || echo "Some checks failed or warned (see above)."
exit $fail
