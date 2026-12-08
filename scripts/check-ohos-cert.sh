#!/bin/bash
# 检查鸿蒙调试签名证书链的有效期。
# DevEco 自动生成的材料在 ~/.ohos/config/；
# 调试证书有效期：实名开发者 1 年，未实名 14 天（Huawei 政策，不可配置）。
set -euo pipefail

for f in "$HOME"/.ohos/config/*.cer; do
  name=$(basename "$f")
  tmpdir=$(mktemp -d)
  openssl crl2pkcs7 -nocrl -certfile "$f" 2>/dev/null \
    | openssl pkcs7 -print_certs 2>/dev/null \
    | awk -v d="$tmpdir" '/BEGIN CERT/{n++} /BEGIN CERT/,/END CERT/{print > (d "/c" n ".pem")}'
  echo "== $name =="
  earliest=""
  for pem in "$tmpdir"/c*.pem; do
    [ -f "$pem" ] || continue
    subject=$(openssl x509 -in "$pem" -noout -subject 2>/dev/null | sed 's/subject=//')
    enddate=$(openssl x509 -in "$pem" -noout -enddate 2>/dev/null | cut -d= -f2)
    echo "  ${subject:-?}"
    echo "    到期: ${enddate:-?}"
    if [ -n "$enddate" ]; then
      ts=$(date -j -f "%b %e %T %Y %Z" "$enddate" +%s 2>/dev/null || date -j -f "%b %d %T %Y %Z" "$enddate" +%s 2>/dev/null || echo 0)
      if [ "$ts" -ne 0 ] && { [ -z "$earliest" ] || [ "$ts" -lt "$earliest_ts" ]; }; then
        earliest="$enddate"; earliest_ts="$ts"
      fi
    fi
  done
  echo "  ⇒ 链上最早到期: ${earliest:-?}（早于此即无法签名）"
  rm -rf "$tmpdir"
done
