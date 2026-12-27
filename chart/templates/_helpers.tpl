{{- define "aviary.check" -}}
{{- if ne .Release.Namespace "aviary-system" }}{{ fail "Install Aviary into the namespace aviary-system: the rules of the cluster name it." }}{{ end }}
{{- range $name := list "image" "keeperImage" }}
{{- if not (regexMatch "^[a-z0-9][a-z0-9._:/-]*@sha256:[0-9a-f]{64}$" (get $.Values $name)) }}{{ fail (printf "%s needs an image with a digest (@sha256:...)." $name) }}{{ end }}
{{- end }}
{{- if not .Values.network.clusterRanges }}{{ fail "network.clusterRanges is missing: without it a run could reach the cluster itself." }}{{ end }}
{{- if not .Values.network.apiServer.ranges }}{{ fail "network.apiServer.ranges is missing: the operator reaches the API server and nothing else." }}{{ end }}
{{- if not .Values.relay.clientRanges }}{{ fail "relay.clientRanges is missing: without it every pod of the cluster reaches the relay." }}{{ end }}
{{- range .Values.core.clientRanges }}
{{- if or (not (regexMatch "^[0-9a-fA-F:.]+/[0-9]{1,3}$" (toString .))) (hasSuffix "/0" (toString .)) }}{{ fail "core.clientRanges names the clients of the core: ranges such as 192.0.2.0/24, never all addresses." }}{{ end }}
{{- end }}
{{- if not (regexMatch "^([0-9]{1,3}([.][0-9]{1,3}){3}|\\[[0-9a-fA-F:.]+\\]):[1-9][0-9]{0,4}$" (toString .Values.clusterPolicy.outsideTarget)) }}{{ fail "clusterPolicy.outsideTarget is missing: the IP and port of a server of the internet that answers, such as 203.0.113.7:443." }}{{ end }}
{{- range $name := list "levels" "images" }}
{{- if not (get $.Values.clusterPolicy $name) }}{{ fail (printf "clusterPolicy.%s is missing: without it no run can start." $name) }}{{ end }}
{{- end }}
{{- if or (lt (int .Values.core.resultDays) 1) (gt (int .Values.core.resultDays) 3650) }}{{ fail "core.resultDays is a number from 1 to 3650." }}{{ end }}
{{- if not .Values.core.keysSecret }}{{ fail "core.keysSecret is missing: without its keys the core does not start." }}{{ end }}
{{- if lt (int .Values.maxRuns) 1 }}{{ fail "maxRuns needs a number above zero." }}{{ end }}
{{- end -}}

{{- /* The RuntimeClass of the level vm, or nothing when the policy offers none. */ -}}
{{- define "aviary.vmClass" -}}
{{- range .Values.clusterPolicy.levels }}{{ if eq (toString .name) "vm" }}{{ required "the level vm needs a runtimeClass" .runtimeClass }}{{ end }}{{ end }}
{{- end -}}

{{- define "aviary.operatorName" -}}system:serviceaccount:aviary-system:aviary-operator{{- end -}}

{{- define "aviary.podSecurity" -}}
runAsNonRoot: true
runAsUser: 10010
runAsGroup: 10010
seccompProfile: {type: RuntimeDefault}
{{- end -}}

{{- define "aviary.containerSecurity" -}}
allowPrivilegeEscalation: false
privileged: false
readOnlyRootFilesystem: true
capabilities: {drop: [ALL]}
{{- end -}}

{{- define "aviary.dns" -}}
- to:
    - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}
  ports: [{protocol: UDP, port: 53}, {protocol: TCP, port: 53}]
{{- end -}}
