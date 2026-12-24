{
  "realm": "secureiot",
  "displayName": "SecureIoT",
  "enabled": true,
  "sslRequired": "external",
  "registrationAllowed": false,
  "loginWithEmailAllowed": false,
  "bruteForceProtected": true,
  "permanentLockout": false,
  "failureFactor": 5,
  "waitIncrementSeconds": 60,
  "maxFailureWaitSeconds": 120,
  "minimumQuickLoginWaitSeconds": 60,
  "quickLoginCheckMilliSeconds": 1000,
  "maxDeltaTimeSeconds": 600,
  "passwordPolicy": "length(10) and notUsername",
  "eventsEnabled": true,
  "eventsExpiration": 86400,
  "eventsListeners": ["jboss-logging"],
  "adminEventsEnabled": true,
  "roles": {
    "realm": [
      {"name": "admin", "description": "SecureIoT operator: can act in the Control Center, Grafana Admin"},
      {"name": "viewer", "description": "Read-only access to dashboards"}
    ]
  },
  "defaultRole": {"name": "default-roles-secureiot"},
  "users": [
    {"username": "equipe-demo", "enabled": true, "email": "equipe-demo@secureiot.local", "emailVerified": true,
     "firstName": "Equipe", "lastName": "SecureIoT",
     "credentials": [{"type": "password", "value": "${ADMIN_USER_PASSWORD}", "temporary": false}],
     "realmRoles": ["admin", "viewer", "default-roles-secureiot"]},
    {"username": "prof-demo", "enabled": true, "email": "prof-demo@secureiot.local", "emailVerified": true,
     "firstName": "Professor", "lastName": "Demo",
     "credentials": [{"type": "password", "value": "${VIEWER_USER_PASSWORD}", "temporary": false}],
     "realmRoles": ["viewer", "default-roles-secureiot"]},
    {"username": "intern-demo", "enabled": true, "email": "intern-demo@secureiot.local", "emailVerified": true,
     "firstName": "Intern", "lastName": "Demo",
     "credentials": [{"type": "password", "value": "${INTERN_USER_PASSWORD}", "temporary": false}],
     "realmRoles": ["viewer", "default-roles-secureiot"]}
  ],
  "clients": [
    {
      "clientId": "grafana", "name": "Grafana", "enabled": true, "protocol": "openid-connect",
      "publicClient": false, "secret": "${GRAFANA_CLIENT_SECRET}",
      "standardFlowEnabled": true, "directAccessGrantsEnabled": false, "implicitFlowEnabled": false,
      "rootUrl": "${PUBLIC_URL}/grafana", "redirectUris": ["${PUBLIC_URL}/grafana/login/generic_oauth"],
      "webOrigins": ["${PUBLIC_URL}"],
      "attributes": {"post.logout.redirect.uris": "${PUBLIC_URL}/grafana/*", "pkce.code.challenge.method": "S256"},
      "protocolMappers": [
        {"name": "realm roles", "protocol": "openid-connect", "protocolMapper": "oidc-usermodel-realm-role-mapper",
         "config": {"claim.name": "roles", "multivalued": "true", "jsonType.label": "String",
                    "id.token.claim": "true", "access.token.claim": "true", "userinfo.token.claim": "true"}}
      ]
    },
    {
      "clientId": "control-center", "name": "SecureIoT Control Center", "enabled": true, "protocol": "openid-connect",
      "publicClient": false, "secret": "${CC_CLIENT_SECRET}",
      "standardFlowEnabled": true, "directAccessGrantsEnabled": false, "implicitFlowEnabled": false,
      "rootUrl": "${PUBLIC_URL}", "redirectUris": ["${PUBLIC_URL}/callback"], "webOrigins": ["${PUBLIC_URL}"],
      "attributes": {"post.logout.redirect.uris": "${PUBLIC_URL}/"},
      "protocolMappers": [
        {"name": "realm roles", "protocol": "openid-connect", "protocolMapper": "oidc-usermodel-realm-role-mapper",
         "config": {"claim.name": "roles", "multivalued": "true", "jsonType.label": "String",
                    "id.token.claim": "true", "access.token.claim": "true", "userinfo.token.claim": "true"}}
      ]
    },
    {
      "clientId": "demo-cli", "name": "Brute-force demo client", "enabled": true, "protocol": "openid-connect",
      "publicClient": true, "standardFlowEnabled": false, "directAccessGrantsEnabled": true
    }
  ]
}
