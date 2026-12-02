#!/bin/sh
set -eu
umask 077
case "$TURN_SECRET" in *[!a-fA-F0-9]*|'') exit 1;; esac
case "$DOMAIN" in *[!a-zA-Z0-9.-]*|'') exit 1;; esac
case "$TURN_BIND_IP:$PUBLIC_IP" in *[!0-9.:]*|'') exit 1;; esac
cat /opt/rd/turnserver.conf > /tmp/rd-turn.conf
{
  printf 'realm=%s\nrelay-ip=%s\nstatic-auth-secret=%s\n' "$DOMAIN" "$TURN_BIND_IP" "$TURN_SECRET"
  if [ "$TURN_BIND_IP" = "$PUBLIC_IP" ]; then
    printf 'external-ip=%s\n' "$PUBLIC_IP"
  else
    printf 'external-ip=%s/%s\n' "$PUBLIC_IP" "$TURN_BIND_IP"
  fi
} >> /tmp/rd-turn.conf
unset TURN_SECRET
exec turnserver -c /tmp/rd-turn.conf
