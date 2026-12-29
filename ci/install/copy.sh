#!/usr/bin/env bash
# The part of the install test that moves an upload to a volume: the administrator adds a location whose clean destination
# is on the copy worker's volume and uploads a clean file to it; KEDA scales the copy worker from 0 to 1, the placement
# becomes done and the file is on the volume. Sourced by run.sh after scan.sh and autoscaling.sh, whose helpers it uses.

# shellcheck disable=SC2154 # $work, $token and $busybox are run.sh's and scan.sh's

# make_copy_volume: the operator's claim, from the cluster's default storage class, whose directory any user may write.
make_copy_volume() {
	k apply -f - <<YAML
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: copy-volume}
spec:
  accessModes: [ReadWriteOnce]
  resources: {requests: {storage: 100Mi}}
YAML
}

copy_replicas() { k get deploy "$FULL-copy" -o jsonpath='{.spec.replicas}'; }
copy_at_none() { [ "$(copy_replicas)" = 0 ]; }

# volume_upload: an upload to the location is accepted, leaving its id in $scan_id. Ingress refuses the location until it
# has read it.
volume_upload() {
	local status
	status=$(ingress_call -X POST -H "Authorization: Bearer $token" -H 'Content-Type: application/octet-stream' \
		--data-binary "@$work/volume.txt" "$(ingress_url '/v1/scans?async=true&name=volume.txt&storage=volume')")
	[ "$status" = 202 ] && scan_id=$(jq -r .scanId "$work/body")
}

# placement_done: the scan's placement is done.
placement_done() {
	[ "$(ingress_call -H "Authorization: Bearer $token" "$(ingress_url "/v1/scans/$scan_id")")" = 200 ] &&
		[ "$(jq -r .placement "$work/body")" = 'done' ]
}

# move_to_volume: needs scan_through_release to have run, for the administrator's session and token.
move_to_volume() {
	local status
	forward_start
	until_ok 60 'web answers through its port-forward' web_answers
	until_ok 60 'ingress answers through its port-forward' ingress_answers
	step 'the copy worker is scaled to none'
	until_ok 300 'the copy worker has no replica' copy_at_none
	step 'the administrator adds a location on the volume, and uploads to it'
	status=$(web_call -X PUT -H 'Content-Type: application/json' -d "$(jq -cn '{config: {user: "admin", flow: "move",
		clean: {path: "/srv/archive"}, pua: "delete", infected: "delete", unsure: "delete"}}')" \
		"$(web_url /ui/api/storage/volume)")
	expect_status 'the location is added' 204 "$status"
	printf 'a clean file for the volume\n' >"$work/volume.txt"
	until_ok 120 'the upload to the location is accepted' volume_upload
	# volume_upload ran in until_ok's shell, which is this one, so $scan_id is set.
	step 'KEDA starts the copy worker, and the placement is done'
	until_ok 600 'the placement is done' placement_done
	[ "$(copy_replicas)" = 1 ] || fail "the copy worker has $(copy_replicas) replicas, wanted 1"
	forward_stop
	step 'the file is on the volume'
	k apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata: {name: read-volume}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: c
      image: $busybox
      command: [sleep, "600"]
      securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
      volumeMounts: [{name: data, mountPath: /data, readOnly: true}]
  volumes: [{name: data, persistentVolumeClaim: {claimName: copy-volume}}]
YAML
	k wait pod/read-volume --for=condition=Ready --timeout=300s
	[ "$(k exec read-volume -- cat /data/volume.txt)" = 'a clean file for the volume' ] ||
		fail "the file on the volume differs: $(k exec read-volume -- ls -l /data)"
	k delete pod read-volume --wait=true
}
