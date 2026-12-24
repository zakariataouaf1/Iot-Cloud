# One simulated sensor = one pod with its own certificate (Secret sensor-__DEVICE__).
# Sensors added later from the Control Center use the same shape.
apiVersion: apps/v1
kind: Deployment
metadata:
  name: sensor-__DEVICE__
  namespace: iot-devices
  labels: {app: sensor, device: __DEVICE__}
spec:
  replicas: 1
  selector:
    matchLabels: {app: sensor, device: __DEVICE__}
  template:
    metadata:
      labels: {app: sensor, device: __DEVICE__}
    spec:
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 10001, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: sensor
          image: ACR/sensor:TAG
          env: [{name: DEVICE_ID, value: __DEVICE__}]
          resources:
            requests: {cpu: 10m, memory: 32Mi}
            limits: {cpu: 100m, memory: 64Mi}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: [ALL]}
          volumeMounts: [{name: cert, mountPath: /certs, readOnly: true}]
      volumes:
        - name: cert
          secret: {secretName: sensor-__DEVICE__}
