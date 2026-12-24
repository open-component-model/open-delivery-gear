# ADR 008: SAP BTP Audit Log Integration Architecture

| Status   | Proposed                  |
|----------|---------------------------|
| Date     | 2026-12-02                |
| Deciders | ODG Maintainers           |

## Context and Problem Statement

ODG-Core needs to integrate with SAP BTP Audit Log service for compliance and governance requirements. The challenge is that ODG-Core already has a mature audit logging system (`odg.audit.emit()`) that emits structured logs via OpenTelemetry/structlog to OpenSearch/Loki, but SAP BTP Audit Log service requires a specific JSON format and OAuth2 authentication, and **does not support OTLP protocol**.

The key technical constraint is that SAP BTP Audit Log service exposes an HTTP REST API (not OTLP-compatible), so logs cannot be forwarded directly from the OpenTelemetry Collector to BTP using standard OTLP exporters.

## Decision Drivers

* **Minimal code changes**: ODG-Core already has 50+ `odg.audit.emit()` call sites that should not require refactoring
* **Fail-safe operation**: BTP integration failures must not break the application or existing audit trail (OpenTelemetry logs)
* **OpenTelemetry alignment**: ODG-Core already uses OpenTelemetry for traces/metrics/logs; solution should fit this architecture
* **OTLP incompatibility**: SAP BTP Audit Log service does not accept OTLP protocol; requires HTTP REST API with SAP-specific JSON format
* **Production readiness**: Solution must be maintainable, testable, and deployable at scale
* **Optional integration**: Not all ODG deployments need BTP compliance; solution must be opt-in
* **Cost efficiency**: Minimize duplication of data, infrastructure overhead, and BTP event volume

## Considered Options

1. **Inline SDK Integration** - Import `sap-cloud-sdk` in ODG-Core, call BTP API directly from application code
2. **OTLP Stack Reuse** - Tag audit logs with `audit.category`, filter in OpenTelemetry Collector, forward to BTP via standard OTLP exporter
3. **Custom Go Exporter** - Build a custom OpenTelemetry Collector exporter in Go that transforms OTLP logs to SAP format and posts to BTP HTTP API
4. **Python Sidecar Bridge** - Build a Python service that receives OTLP logs from collector and forwards to BTP
5. **Transform Processor Workaround** - Use collector's transform processor + standard HTTP exporter to send to BTP

## Pros and Cons of the Options

### Option 1: Inline SDK Integration

Directly integrate `sap-cloud-sdk` Python library into ODG-Core application code.

**Pros:**

* Simple to understand - direct API calls
* No additional infrastructure (no collector changes)
* Full control over event construction
* Can reuse existing `odg.audit.emit()` callsites

**Cons:**

* Adds Python dependency (`sap-cloud-sdk`) to ODG-Core
* BTP failures could impact application (despite try/except)
* OAuth2 token management in application process
* Tight coupling between ODG and BTP
* Every `odg.audit.emit()` call becomes synchronous HTTP request (latency)
* Difficult to disable BTP integration without code changes
* No batching/retries at infrastructure level

### Option 2: OTLP Stack Reuse

Tag existing `odg.audit.emit()` logs with `audit.category` attribute, filter in OpenTelemetry Collector, forward to BTP via standard OTLP exporter.

**Pros:**

* Minimal code changes (just add `audit.category` tag)
* Leverages existing OpenTelemetry infrastructure
* Clean separation: app emits logs, collector handles delivery
* Fail-safe by design (collector errors don't break app)

**Cons:**

* **Blocked by technical constraint**: SAP BTP Audit Log service does not support OTLP protocol
* Would require SAP to add OTLP receiver endpoint (not available as of 2026-12-02)
* No standard OTLP exporter can send to BTP's HTTP REST API

### Option 3: Custom Go Exporter

Build a custom OpenTelemetry Collector exporter (`btpauditlogexporter`) in Go that transforms OTLP logs to SAP JSON format and posts to BTP HTTP API.

**Pros:**

* Native OpenTelemetry Collector component (production-grade)
* Clean separation: app emits OTLP, collector handles BTP integration
* No changes to ODG-Core application code (just tag logs)
* Fail-safe: collector errors don't break app
* Reusable: can be contributed to opentelemetry-collector-contrib
* Efficient: Go performance, batching, retries built-in
* Standard deployment: collectors already deployed in ODG infrastructure
* OAuth2 token management handled by exporter (cached, auto-refreshed)
* Easy to enable/disable via collector config

**Cons:**

* Build step required (OpenTelemetry Collector Builder)
* Learning curve for collector exporter interface
* Maintenance of Go code alongside Python codebase

### Option 4: Python Sidecar Bridge

Build a standalone Python service that receives OTLP logs from collector and forwards to BTP.

**Pros:**

* Familiar language (Python)
* Fast prototyping
* Can reuse `sap-cloud-sdk` Python library
* Independent deployment/versioning

**Cons:**

* Extra network hop (collector → sidecar → BTP) adds latency
* Another service to deploy/monitor/maintain
* Duplicates functionality (collector already does filtering/batching)
* Not idiomatic for OpenTelemetry ecosystem
* Requires separate deployment manifest

### Option 5: Transform Processor Workaround

Use OpenTelemetry Collector's `transform` processor to build SAP JSON format, then send via standard `httpexporter`.

**Pros:**

* No custom code required
* Uses only standard collector components

**Cons:**

* Transform processor has limited capabilities (cannot build complex nested JSON)
* **OAuth2 token management not supported**: no built-in way to fetch and refresh OAuth2 tokens
* Would need multiple exporters (one per SAP endpoint: security-events, data-accesses, etc.)
* Hacky and unmaintainable
* Config would be extremely complex

## Decision Outcome

Chosen option **3: Custom Go Exporter**, because:

1. **Production-ready**: Native OpenTelemetry Collector component with built-in retry, batching, monitoring
2. **Clean architecture**: Application remains agnostic of BTP; collector handles all BTP integration complexity
3. **Fail-safe**: BTP failures isolated in collector; application continues with existing OpenTelemetry audit trail
4. **Minimal code changes**: ODG-Core only needs to add `audit.category` attribute to existing `odg.audit.emit()` calls
5. **Reusable**: Custom exporter can be open-sourced and contributed to opentelemetry-collector-contrib for broader community benefit
6. **Aligns with ODG infrastructure**: OpenTelemetry Collectors already deployed; adding one exporter is simpler than deploying a new service
7. **Performance**: Go implementation provides efficiency; OAuth2 token caching avoids repeated auth calls
8. **Future-proof**: If SAP adds OTLP support in future, easy to migrate (keep collector config, swap exporter)

Option 1 (Inline SDK) was rejected because it tightly couples ODG to BTP and adds synchronous HTTP calls to the request path.

Option 2 (OTLP Stack Reuse) is ideal but blocked by SAP's lack of OTLP support; this decision should be revisited if SAP adds OTLP receiver.

Option 4 (Python Sidecar) adds unnecessary infrastructure complexity for functionality that fits naturally in the collector.

Option 5 (Transform Processor) is technically infeasible due to OAuth2 and JSON transformation limitations.

## More Information

### High-level Architecture

```mermaid
graph TB
    subgraph ODG["ODG-Core Application (Python)"]
        APP["odg.audit.emit(<br/>action='rescoring_write',<br/>audit_category='data-modification', ← ADD THIS<br/>user=user, ...)"]
    end

    subgraph COLLECTOR["OpenTelemetry Collector (Custom Build)"]
        RECV["Receivers<br/>otlp (gRPC/HTTP)"]
        PROC["Processors<br/>- filter: audit.category != nil<br/>- batch: 10 logs / 1s"]
        EXP["Exporters<br/>- otlphttp → OpenSearch (all logs)<br/>- btpauditlogexporter → BTP (audit only) ← NEW"]
        
        RECV --> PROC
        PROC --> EXP
    end

    subgraph EXPORTER["btpauditlogexporter (Custom Go Component)"]
        TRANSFORM["1. OAuth2 token fetch/cache/refresh<br/>2. Transform OTLP → SAP JSON format<br/>   - audit.category → endpoint mapping<br/>   - audit.* attributes → SAP fields<br/>3. HTTP POST to BTP API"]
        ENDPOINTS["POST /audit-log/oauth2/v2/security-events<br/>POST /audit-log/oauth2/v2/data-accesses<br/>POST /audit-log/oauth2/v2/data-modifications<br/>POST /audit-log/oauth2/v2/configuration-changes"]
        
        TRANSFORM --> ENDPOINTS
    end

    BTP["SAP BTP Audit Log Service"]

    APP -->|"Emits OTLP logs (gRPC)"| RECV
    EXP -->|"Via btpauditlogexporter"| TRANSFORM
    ENDPOINTS -->|"HTTPS + OAuth2"| BTP

    style APP fill:#e1f5ff
    style COLLECTOR fill:#fff4e6
    style EXPORTER fill:#e8f5e9
    style BTP fill:#fce4ec
```

### Contract

#### Application → Collector

**Protocol**: OTLP (gRPC or HTTP)

**Log Attributes**:

```python
{
    # Required: Determines SAP endpoint and event type
    "audit.category": "security" | "data-access" | "data-modification" | "configuration",
    
    # Common fields
    "audit.user": "user@example.com",
    "audit.tenant": "$PROVIDER" | "$SUBSCRIBER",
    
    # Security event specific
    "audit.data": "Event description",
    "audit.ip": "192.168.1.1",
    "audit.identity_provider": "github.com",
    
    # Data access/modification specific
    "audit.object.type": "Customer",
    "audit.object.id": {"customer_id": "123"},
    "audit.subject.type": "user",
    "audit.subject.id": {"user_id": "456"},
    "audit.subject.role": "customer",
    
    # Attributes array
    "audit.attributes": [
        {"name": "field1", "old": "val1", "new": "val2"},
        ...
    ]
}
```

#### Collector → BTP

**Protocol**: HTTP REST API with OAuth2

**Authentication**: 
- OAuth2 Client Credentials flow
- Token endpoint: `https://<tenant>.authentication.<region>.hana.ondemand.com/oauth/token`
- Cached with auto-refresh

**Endpoints**:
- `POST /audit-log/oauth2/v2/security-events`
- `POST /audit-log/oauth2/v2/data-accesses`
- `POST /audit-log/oauth2/v2/data-modifications`
- `POST /audit-log/oauth2/v2/configuration-changes`

**Payload**: SAP-specific JSON (see SAP Cloud SDK models)

## Discovery and Distribution

### Implementation Steps

1. **Phase 1: Custom Exporter Development** (Complete)
   - Build `btpauditlogexporter` Go module
   - Implement OTLP → SAP JSON transformation
   - Add OAuth2 client credentials flow
   - Unit tests

2. **Phase 2: Collector Build**
   - Create `builder-config.yaml` for OpenTelemetry Collector Builder
   - Compile custom collector with BTP exporter
   - Test with demo application

3. **Phase 3: ODG-Core Integration**
   - Update `odg/audit.py` to add `audit.category` attribute
   - Map existing `action` values to categories

4. **Phase 4: Infrastructure Deployment**
   - Build custom collector Docker image
   - Create Kubernetes ConfigMap for collector config
   - Create Kubernetes Secret for BTP credentials
   - Deploy collector as DaemonSet or Deployment
   - Update ODG-Core to send OTLP to collector

## Conclusion

The Custom Go Exporter approach provides a production-ready, fail-safe, and architecturally clean solution for integrating ODG-Core with SAP BTP Audit Log service. It leverages existing OpenTelemetry infrastructure, requires minimal application code changes, and isolates BTP integration complexity in the collector layer where it belongs.

The implementation is complete and ready for deployment. The custom exporter can be open-sourced to benefit the broader OpenTelemetry community facing similar integration challenges with SAP BTP.

**Expected Impact**:
- **Zero application downtime**: BTP integration failures isolated in collector
- **Minimal code changes**: ~5 lines added to `odg/audit.py`
- **Compliance achieved**: All audit events forwarded to BTP for governance
- **Community benefit**: Custom exporter reusable by other SAP customers
- **Maintainability**: Standard OpenTelemetry tooling and patterns
