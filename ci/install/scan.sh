#!/usr/bin/env bash
# The part of the install test that uses the release: the initial administrator signs in through web, makes a token,
# and sends a file the signatures call infected and a clean one to ingress. Sourced by run.sh, after lib.sh; it needs
# $work (the directory with ca.crt), curl, jq, openssl and od. Nothing here prints a password, a seed or a token.

# shellcheck disable=SC2154 # $work is made by run.sh before any of this runs
web_port=18080
ingress_port=18081
forwards=()

# forward_start: the two Services, reached from here with the kubectl port-forward this test starts and stops.
forward_start() {
	kubectl -n "$NS" port-forward "svc/$FULL-web" "$web_port:8080" >"$work/forward-web.log" 2>&1 &
	forwards+=($!)
	kubectl -n "$NS" port-forward "svc/$FULL-ingress" "$ingress_port:8080" >"$work/forward-ingress.log" 2>&1 &
	forwards+=($!)
}
forward_stop() {
	[ "${#forwards[@]}" -eq 0 ] || kill "${forwards[@]}" 2>/dev/null || true
	forwards=()
}

# web_call and ingress_call: curl as a client of the Service's name, with the authority that signed its certificate,
# so the certificate is checked. The response's body is in $work/body and its status is printed.
web_call() {
	curl -sS --max-time 60 --cacert "$work/ca.crt" -b "$work/jar" -c "$work/jar" \
		--connect-to "$FULL-web.$NS.svc:8080:127.0.0.1:$web_port" -o "$work/body" -w '%{http_code}' "$@"
}
ingress_call() {
	curl -sS --max-time 120 --cacert "$work/ca.crt" \
		--connect-to "$FULL-ingress.$NS.svc:8080:127.0.0.1:$ingress_port" -o "$work/body" -w '%{http_code}' "$@"
}
web_url() { printf 'https://%s-web.%s.svc:8080%s' "$FULL" "$NS" "$1"; }
ingress_url() { printf 'https://%s-ingress.%s.svc:8080%s' "$FULL" "$NS" "$1"; }

web_answers() { [ "$(web_call "$(web_url /auth/options)")" = 200 ]; }
ingress_answers() { [ "$(ingress_call "$(ingress_url /v1/scans/x)")" != 000 ]; }

# totp SECRET [STEP]: the six-digit code (RFC 6238: HMAC-SHA1, 30-second steps) of a Base32 seed, for now or for a step.
totp() {
	local key step counter mac offset
	key=$(printf '%s' "$1" | base32 -d | od -An -tx1 | tr -d ' \n')
	step=${2:-$(($(date +%s) / 30))}
	counter=$(printf '%016x' "$step" | sed 's/../\\x&/g')
	# shellcheck disable=SC2059 # the counter is \x escapes made above
	mac=$(printf "$counter" | openssl dgst -sha1 -mac HMAC -macopt "hexkey:$key" -binary | od -An -tx1 | tr -d ' \n')
	offset=$((16#${mac: -1}))
	printf '%06d' $(((16#${mac:offset*2:8} & 0x7fffffff) % 1000000))
}

# expect_status WHAT WANTED GOT: fails, with the body (a problem report: no secret is in it), unless they are equal.
expect_status() {
	[ "$3" = "$2" ] || fail "$1: status $3, wanted $2: $(head -c 400 "$work/body")"
}

# admin_token: signs in as the initial administrator with the password in the release's Secret, sets up the second
# factor if the sign-in asks for one, changes the password when it must be changed, makes a token through the UI API,
# and leaves it in $token.
admin_token() {
	local password new status secret pending enrol must_change
	password=$(k get secret "$REL-initial-admin" -o jsonpath='{.data.password}' | base64 -d)
	rm -f "$work/jar"
	status=$(web_call -X POST -H 'Content-Type: application/json' \
		-d "$(jq -cn --arg p "$password" '{username: "admin", password: $p}')" "$(web_url /auth/local)")
	expect_status 'the administrator signs in' 200 "$status"
	# What the sign-in says is read before the next call: the UI API refuses everything but the second factor and the
	# password while either is owed, /ui/api/me included.
	pending=$(jq -r .mfaPending "$work/body")
	enrol=$(jq -r .enrol "$work/body")
	must_change=$(jq -r .passwordChange "$work/body")
	if [ "$pending" = true ]; then
		[ "$enrol" = true ] || fail 'the administrator has a second factor already, in a new installation'
		status=$(web_call -X POST "$(web_url /auth/mfa/enrol)")
		expect_status 'the second factor is started' 200 "$status"
		secret=$(jq -r .secret "$work/body")
		status=$(web_call -X POST -H 'Content-Type: application/json' -d "$(jq -cn --arg c "$(totp "$secret")" '{code: $c}')" \
			"$(web_url /auth/mfa/confirm)")
		expect_status 'the second factor is confirmed' 200 "$status"
	fi
	if [ "$must_change" = true ]; then
		new=$(openssl rand -hex 16)
		status=$(web_call -X POST -H 'Content-Type: application/json' \
			-d "$(jq -cn --arg c "$password" --arg n "$new" '{current: $c, new: $n}')" "$(web_url /ui/api/me/password)")
		expect_status 'the password is changed' 204 "$status"
	fi
	status=$(web_call "$(web_url /ui/api/me)")
	expect_status 'the signed-in administrator is read' 200 "$status"
	[ "$(jq -r .passwordChange "$work/body")" = false ] || fail 'the administrator must still change the password'
	status=$(web_call -X POST -H 'Content-Type: application/json' \
		-d "$(jq -cn --arg e "$(date -u -d '+1 hour' +%Y-%m-%dT%H:%M:%SZ)" '{label: "install test", expiresAt: $e}')" \
		"$(web_url /ui/api/tokens)")
	expect_status 'the token is made' 201 "$status"
	token=$(jq -r .token "$work/body")
	[ -n "$token" ] && [ "$token" != null ] || fail 'the token response has no token'
}

# scan_completed: the scan in $scan_id is read from ingress and is completed.
scan_completed() {
	[ "$(ingress_call -H "Authorization: Bearer $token" "$(ingress_url "/v1/scans/$scan_id")")" = 200 ] &&
		[ "$(jq -r .state "$work/body")" = completed ]
}

# scan_outcome FILE NAME: sends the file to ingress with the token and leaves the scan's outcome in $outcome. The
# request waits for the result; if it answers 202 the scan is read until it is completed.
scan_outcome() {
	local status
	status=$(ingress_call -X POST -H "Authorization: Bearer $token" -H 'Content-Type: application/octet-stream' \
		--data-binary "@$1" "$(ingress_url "/v1/scans?name=$2")")
	case $status in
	200) ;;
	202)
		scan_id=$(jq -r .scanId "$work/body")
		until_ok 180 "the scan of $2 completes" scan_completed
		;;
	*) fail "sending $2: status $status: $(head -c 400 "$work/body")" ;;
	esac
	outcome=$(jq -r .outcome "$work/body")
}

# scan_through_release: the checks. The EICAR test file is written here in two pieces, so that this file is not one.
scan_through_release() {
	local eicar_a eicar_b
	: "${work:?run.sh makes the work directory}"
	forward_start
	until_ok 60 'web answers through its port-forward' web_answers
	until_ok 60 'ingress answers through its port-forward' ingress_answers
	step 'the initial administrator signs in and makes a token'
	admin_token
	step 'a clean file and the EICAR test file are scanned'
	# shellcheck disable=SC2016 # the test file's text is not to be expanded
	eicar_a='X5O!P%@AP[4\PZX54(P^)7CC)7}$EICAR-STANDARD-'
	# shellcheck disable=SC2016 # as above
	eicar_b='ANTIVIRUS-TEST-FILE!$H+H*'
	printf 'a clean file\n' >"$work/clean.txt"
	printf '%s%s' "$eicar_a" "$eicar_b" >"$work/eicar.txt"
	scan_outcome "$work/clean.txt" clean.txt
	[ "$outcome" = clean ] || fail "the clean file's outcome is '$outcome', wanted clean: $(head -c 600 "$work/body")"
	scan_outcome "$work/eicar.txt" eicar.txt
	[ "$outcome" = infected ] || fail "the EICAR file's outcome is '$outcome', wanted infected: $(head -c 600 "$work/body")"
	forward_stop
}
