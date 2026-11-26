$version: "2"
$operationInputSuffix: "Request"
$operationOutputSuffix: "Response"

namespace com.redhat.rosa.trustedactions

use aws.protocols#restJson1

/// The Trusted Actions API provides a controlled interface for executing
/// **Trusted Actions** (TAs) against Red Hat managed clusters and AWS
/// resources.
///
/// Operators submit actions through the API; each execution is tracked,
/// dispatched, and produces artifacts (output and logs) that can be
/// retrieved through the API.
///
/// All URIs are relative to the `/api/v0/trusted-actions` base path of the
/// API gateway.
///
/// Authentication uses an OCM JWT bearer token. The token is validated against
/// the Red Hat SSO JWKS endpoint; caller identity is extracted from the
/// `username` JWT claim, with a fallback to `preferred_username`.
@title("Trusted Actions API")
@restJson1
@httpBearerAuth
service TrustedActions {
    version: "0.0.1"
    operations: [
        Catalog
        Describe
        CreateExecution
        GetExecution
        GetExecutionOutput
        ListExecutions
        ListAuditEntries
    ]
}

// ---------------------------------------------------------------------------
// Catalog
// ---------------------------------------------------------------------------
/// List all available Trusted Actions.
///
/// Returns the catalog of all registered Trusted Actions with name, scope,
/// type, and description. Parameters are not included; use Describe for full
/// details.
@examples([
    {
        title: "List the catalog"
        output: {
            body: {
                items: [
                    {
                        name: "get_pods"
                        scope: "kube-api"
                        type: "read"
                        description: "List pods with status, restarts, age, and node placement"
                    }
                ]
                total: 1
            }
        }
    }
])
@readonly
@tags(["Catalog"])
@http(method: "GET", uri: "/", code: 200)
operation Catalog {
    input := {}

    output := {
        @required
        @httpPayload
        body: TrustedActionCatalog
    }
}

/// Describe a specific Trusted Action.
///
/// Returns full details of a Trusted Action including parameter definitions,
/// authorization policy, write cooldown, and dry-run configuration.
@examples([
    {
        title: "Describe get_pods"
        input: { action: "get_pods" }
        output: {
            body: {
                name: "get_pods"
                scope: "kube-api"
                type: "read"
                description: "List pods with status, restarts, age, and node placement"
                authorization: { approval: "none" }
                write_cooldown_seconds: 0
                dry_run_action: ""
                params: [
                    {
                        name: "namespace"
                        required: false
                        default: ""
                        description: "Target namespace (required unless all_namespaces=true)"
                    }
                ]
            }
        }
    }
    {
        title: "Unknown action"
        input: { action: "get_secretz" }
        error: {
            shapeId: NotFoundError
            content: {
                body: { kind: "Error", code: "unknown-action", reason: "Trusted action not found: get_secretz" }
            }
        }
    }
])
@readonly
@tags(["Catalog"])
@http(method: "GET", uri: "/{action}", code: 200)
operation Describe {
    input := {
        /// Trusted Action name (e.g. get_pods, rollout_restart)
        @required
        @httpLabel
        action: String
    }

    output := {
        @required
        @httpPayload
        body: TrustedAction
    }

    errors: [
        NotFoundError
    ]
}

// ---------------------------------------------------------------------------
// Executions
// ---------------------------------------------------------------------------
/// Execute a Trusted Action on a target cluster.
///
/// Returns 202 Accepted with an execution ID. The execution is dispatched for
/// processing and can be polled via GetExecution.
@examples([
    {
        title: "Run get_pods"
        input: {
            action: "get_pods"
            body: {
                target_cluster: "id-12345"
                jira: "ROSAENG-1234"
                params: { namespace: "openshift-logging", name: "collector-abc-123" }
            }
        }
        output: {
            body: {
                id: "fa65418c-f4eb-4f5c-8314-baaeb695ba7d"
                username: "srep-user"
                action: "get_pods"
                target_cluster: "id-12345"
                scope: "kube-api"
                type: "read"
                jira: "ROSAENG-1234"
                approval_state: "not_required"
                status: "pending"
                revision: "a1b2c3d"
                params: { namespace: "openshift-logging", name: "collector-abc-123" }
                dry_run: false
                force: false
                created_at: "2026-06-12T10:00:00Z"
                updated_at: "2026-06-12T10:00:00Z"
                links: {
                    self: { href: "/api/v0/trusted-actions/runs/fa65418c-f4eb-4f5c-8314-baaeb695ba7d", method: "GET" }
                }
            }
        }
    }
    {
        title: "Invalid parameters"
        input: {
            action: "get_pods"
            body: { target_cluster: "id-12345", jira: "ROSAENG-1234" }
        }
        error: {
            shapeId: BadRequestError
            content: {
                body: { kind: "Error", code: "invalid-params", reason: "specify namespace or set all_namespaces=true" }
            }
        }
    }
    {
        title: "Missing target cluster"
        input: {
            action: "get_pods"
            body: { target_cluster: "id-12345", jira: "ROSAENG-1234" }
        }
        error: {
            shapeId: BadRequestError
            content: {
                body: { kind: "Error", code: "missing-target-cluster", reason: "target_cluster is required" }
            }
        }
    }
    {
        title: "Missing Jira ticket"
        input: {
            action: "get_pods"
            body: { target_cluster: "id-12345", jira: "ROSAENG-1234" }
        }
        error: {
            shapeId: BadRequestError
            content: {
                body: { kind: "Error", code: "missing-jira", reason: "jira is required" }
            }
        }
    }
    {
        title: "Invalid Jira format"
        input: {
            action: "get_pods"
            body: { target_cluster: "id-12345", jira: "ROSAENG-1234" }
        }
        error: {
            shapeId: BadRequestError
            content: {
                body: {
                    kind: "Error"
                    code: "invalid-jira"
                    reason: "jira does not have correct format; expected PROJECT-NUMBER (e.g. ROSAENG-1234)"
                }
            }
        }
    }
    {
        title: "Unknown action"
        input: {
            action: "get_secretz"
            body: { target_cluster: "id-12345", jira: "ROSAENG-1234" }
        }
        error: {
            shapeId: NotFoundError
            content: {
                body: { kind: "Error", code: "unknown-action", reason: "Trusted action not found: get_secretz" }
            }
        }
    }
    {
        title: "Write cooldown active"
        input: {
            action: "rollout_restart"
            body: { target_cluster: "mc-useast1-1", jira: "ROSAENG-1234" }
        }
        error: {
            shapeId: RateLimitedError
            content: {
                body: {
                    kind: "Error"
                    code: "write-cooldown"
                    reason: "action 'rollout_restart' was executed on 'mc-useast1-1' recently (cooldown: 300s); use force=true to bypass"
                }
            }
        }
    }
    {
        title: "Max concurrent limit reached"
        input: {
            action: "get_pods"
            body: { target_cluster: "mc-useast1-1", jira: "ROSAENG-1234" }
        }
        error: {
            shapeId: RateLimitedError
            content: {
                body: {
                    kind: "Error"
                    code: "max-concurrent"
                    reason: "target 'mc-useast1-1' has 10 active executions (max: 10); wait for some to complete"
                }
            }
        }
    }
    {
        title: "Store failure"
        input: {
            action: "get_pods"
            body: { target_cluster: "id-12345", jira: "ROSAENG-1234" }
        }
        error: {
            shapeId: InternalError
            content: {
                body: { kind: "Error", code: "store-error", reason: "Failed to create execution" }
            }
        }
    }
    {
        title: "Dispatch failure"
        input: {
            action: "get_pods"
            body: { target_cluster: "id-12345", jira: "ROSAENG-1234" }
        }
        error: {
            shapeId: DispatchError
            content: {
                body: { kind: "Error", code: "dispatch-error", reason: "Failed to dispatch trusted action" }
            }
        }
    }
])
@tags(["Executions"])
@http(method: "POST", uri: "/{action}/run", code: 202)
operation CreateExecution {
    input := {
        /// Trusted Action name (e.g. get_pods, rollout_restart)
        @required
        @httpLabel
        action: String

        @required
        @httpPayload
        body: ExecutionRequest
    }

    output := {
        @required
        @httpPayload
        body: Execution
    }

    errors: [
        BadRequestError
        NotFoundError
        RateLimitedError
        InternalError
        DispatchError
    ]
}

/// Retrieve an execution's metadata.
///
/// Output can be fetched with GetExecutionOutput for terminal executions
/// (succeeded, failed, timed_out).
@examples([
    {
        title: "A completed execution"
        input: { id: "fa65418c-f4eb-4f5c-8314-baaeb695ba7d" }
        output: {
            body: {
                id: "fa65418c-f4eb-4f5c-8314-baaeb695ba7d"
                username: "srep-user"
                action: "get_pods"
                target_cluster: "id-12345"
                scope: "kube-api"
                type: "read"
                jira: "ROSAENG-1234"
                approval_state: "not_required"
                status: "succeeded"
                revision: "a1b2c3d"
                params: { namespace: "openshift-logging", name: "collector-abc-123" }
                dry_run: false
                force: false
                created_at: "2026-06-12T10:00:00Z"
                updated_at: "2026-06-12T10:00:29Z"
                completed_at: "2026-06-12T10:00:29Z"
                runner_seconds: 5
                upload_seconds: 12
                duration_seconds: 29
                links: {
                    self: { href: "/api/v0/trusted-actions/runs/fa65418c-f4eb-4f5c-8314-baaeb695ba7d", method: "GET" }
                    output: { href: "/api/v0/trusted-actions/runs/fa65418c-f4eb-4f5c-8314-baaeb695ba7d/output", method: "GET" }
                }
            }
        }
    }
    {
        title: "Execution not found"
        input: { id: "00000000-0000-0000-0000-000000000000" }
        error: {
            shapeId: NotFoundError
            content: {
                body: { kind: "Error", code: "not-found", reason: "Execution not found" }
            }
        }
    }
])
@readonly
@tags(["Executions"])
@http(method: "GET", uri: "/runs/{id}", code: 200)
operation GetExecution {
    input := {
        /// Execution ID (UUID)
        @required
        @httpLabel
        id: String
    }

    output := {
        @required
        @httpPayload
        body: Execution
    }

    errors: [
        NotFoundError
    ]
}

/// Retrieve an execution's output.
///
/// Only works for terminal executions (succeeded, failed, timed_out).
@examples([
    {
        title: "Output of a completed execution"
        input: { exec_id: "fa65418c-f4eb-4f5c-8314-baaeb695ba7d" }
        output: {
            body: {
                message: "listed 0 pods in kube-system"
                resources: []
                links: {
                    self: { href: "/api/v0/trusted-actions/runs/fa65418c-f4eb-4f5c-8314-baaeb695ba7d/output", method: "GET" }
                    execution: { href: "/api/v0/trusted-actions/runs/fa65418c-f4eb-4f5c-8314-baaeb695ba7d", method: "GET" }
                }
            }
        }
    }
    {
        title: "No output or execution not found"
        input: { exec_id: "00000000-0000-0000-0000-000000000000" }
        error: {
            shapeId: NotFoundError
            content: {
                body: { kind: "Error", code: "not-found", reason: "No output for the execution or execution not found" }
            }
        }
    }
])
@readonly
@tags(["Executions"])
@suppress(["OperationNameAmbiguity"])
@http(method: "GET", uri: "/runs/{exec_id}/output", code: 200)
operation GetExecutionOutput {
    input := {
        /// Execution ID (UUID)
        @required
        @httpLabel
        exec_id: String
    }

    output := {
        @required
        @httpPayload
        body: ExecutionOutput
    }

    errors: [
        NotFoundError
    ]
}

/// List executions for the authenticated account with filtering and
/// pagination.
///
/// Results are sorted by created_at descending (most recent first). List
/// responses include metadata only; use GetExecutionOutput to fetch the output
/// for each execution.
@examples([
    {
        title: "Executions from the last 24 hours"
        input: { since: "24h" }
        output: {
            body: {
                items: [
                    {
                        id: "fa65418c-f4eb-4f5c-8314-baaeb695ba7d"
                        username: "srep-user"
                        action: "get_pods"
                        target_cluster: "id-12345"
                        scope: "kube-api"
                        type: "read"
                        jira: "ROSAENG-1234"
                        approval_state: "not_required"
                        status: "succeeded"
                        revision: "a1b2c3d"
                        params: { namespace: "openshift-logging", name: "collector-abc-123" }
                        dry_run: false
                        force: false
                        created_at: "2026-06-12T10:00:00Z"
                        updated_at: "2026-06-12T10:00:29Z"
                        completed_at: "2026-06-12T10:00:29Z"
                        runner_seconds: 5
                        upload_seconds: 12
                        duration_seconds: 29
                        links: {
                            self: { href: "/api/v0/trusted-actions/runs/fa65418c-f4eb-4f5c-8314-baaeb695ba7d", method: "GET" }
                        }
                    }
                ]
                total: 1
                page: 1
                limit: 20
                has_more: false
            }
        }
    }
    {
        title: "Executions since a specific time"
        input: { since: "2026-06-10T00:00:00Z", status: "failed" }
        output: {
            body: {
                items: []
                total: 0
                page: 1
                limit: 20
                has_more: false
            }
        }
    }
])
@readonly
@tags(["Executions"])
@http(method: "GET", uri: "/runs", code: 200)
operation ListExecutions {
    input := {
        /// Page number (1-based)
        @httpQuery("page")
        @range(min: 1)
        page: Integer = 1

        /// Max results per page (1-100)
        @httpQuery("limit")
        @range(min: 1, max: 100)
        limit: Integer = 20

        /// Filter by execution status
        @httpQuery("status")
        status: ExecutionStatus

        /// Filter by Trusted Action name (exact match)
        @httpQuery("action")
        action: String

        /// Filter by target cluster (exact match)
        @httpQuery("target")
        target: String

        /// Filter by operator name (exact match)
        @httpQuery("operator")
        operator: String

        /// Filter by scope
        @httpQuery("scope")
        scope: Scope

        /// Filter by type
        @httpQuery("type")
        type: ActionType

        /// Filter by approval state
        @httpQuery("approval_state")
        approval_state: ApprovalState

        /// Filter by dry-run flag
        @httpQuery("dry_run")
        dry_run: BooleanString

        /// Filter by force flag
        @httpQuery("force")
        force: BooleanString

        /// Time filter. Accepts duration shorthand (30s, 5m, 1h, 24h, 7d) or
        /// RFC3339 timestamp (2026-06-10T00:00:00Z).
        @httpQuery("since")
        since: String
    }

    output := {
        @required
        @httpPayload
        body: ExecutionList
    }
}

// ---------------------------------------------------------------------------
// Audit
// ---------------------------------------------------------------------------
/// List audit log entries for the authenticated account.
///
/// Every API call (except catalog and describe) is recorded. Entries are
/// sorted by timestamp descending (most recent first). All entries share a
/// uniform schema; fields not applicable to a given call type are empty
/// strings.
@examples([
    {
        title: "Recent audit entries"
        input: { since: "1h" }
        output: {
            body: {
                kind: "AuditList"
                items: [
                    {
                        id: "e2f91a3b-5c1d-4a7e-9b2f-3d4c5e6f7a8b"
                        username: "srep-user"
                        method: "POST"
                        path: "/api/v0/trusted-actions/get_pods/run"
                        action: "get_pods"
                        target_cluster: "mc-useast1-1"
                        execution_id: "1a2cc9ec-fac0-43eb-ba2b-b3f1124f6aea"
                        jira: "ROSAENG-1234"
                        approval_state: "not_required"
                        status_code: 202
                        timestamp: "2026-06-12T10:00:00.123456789Z"
                    }
                ]
                total: 1
                page: 1
                limit: 50
                has_more: false
            }
        }
    }
    {
        title: "Audit logging not enabled"
        input: {}
        error: {
            shapeId: NotFoundError
            content: {
                body: { kind: "Error", code: "audit-disabled", reason: "Audit logging is not enabled" }
            }
        }
    }
])
@readonly
@tags(["Audit"])
@http(method: "GET", uri: "/audit", code: 200)
operation ListAuditEntries {
    input := {
        /// Page number (1-based)
        @httpQuery("page")
        @range(min: 1)
        page: Integer = 1

        /// Max results per page (1-200)
        @httpQuery("limit")
        @range(min: 1, max: 200)
        limit: Integer = 50

        /// Filter by Trusted Action name
        @httpQuery("action")
        action: String

        /// Filter by target cluster
        @httpQuery("target")
        target: String

        /// Filter by operator name
        @httpQuery("operator")
        operator: String

        /// Filter by HTTP method
        @httpQuery("method")
        method: HttpMethod

        /// Filter by approval state
        @httpQuery("approval_state")
        approval_state: ApprovalState

        /// Time filter. Accepts duration shorthand (30s, 5m, 1h, 24h, 7d) or
        /// RFC3339 timestamp.
        @httpQuery("since")
        since: String
    }

    output := {
        @required
        @httpPayload
        body: AuditList
    }

    errors: [
        NotFoundError
    ]
}

// ---------------------------------------------------------------------------
// Trusted Action shapes
// ---------------------------------------------------------------------------
structure TrustedActionCatalog {
    /// Available Trusted Actions (sorted alphabetically by name)
    @required
    items: TrustedActionSummaryList

    /// Total number of available Trusted Actions
    @required
    total: Integer
}

structure TrustedAction with [TrustedActionSummaryFields] {
    /// Authorization policy for this TA.
    authorization: TrustedActionAuthorization

    /// Per-TA write cooldown override in seconds (0 uses global default)
    write_cooldown_seconds: Integer

    /// Name of a read TA to execute when dry_run is set
    dry_run_action: String

    /// Full parameter definitions
    params: TrustedActionParamList
}

@mixin
structure TrustedActionSummaryFields {
    /// Trusted Action name, for example `get_pods`
    @required
    name: String

    @required
    scope: Scope

    @required
    type: ActionType

    /// Human-readable description of the action
    @required
    description: String
}

structure TrustedActionSummary with [TrustedActionSummaryFields] {}

list TrustedActionSummaryList {
    member: TrustedActionSummary
}

/// Authorization policy for a Trusted Action. The approval field is "none"
/// (no approval needed) or a structured object defining approval requirements.
structure TrustedActionAuthorization {
    /// Approval policy: "none" or structured approval requirements
    approval: String
}

structure TrustedActionParam {
    /// Parameter name, for example `namespace`
    @required
    name: String

    /// Whether the parameter is required
    required: Boolean

    /// Default value (empty string if none)
    default: String

    /// Human-readable parameter description
    description: String
}

list TrustedActionParamList {
    member: TrustedActionParam
}

/// Where the Trusted Action executes (Kubernetes API or AWS API)
enum Scope {
    KUBE_API = "kube-api"
    AWS_API = "aws-api"
}

/// Whether the Trusted Action is read-only or mutating
enum ActionType {
    READ = "read"
    WRITE = "write"
}

// ---------------------------------------------------------------------------
// Execution shapes
// ---------------------------------------------------------------------------
structure Execution {
    /// Execution ID (UUID)
    @required
    id: String

    /// OCM username of caller, for example `srep-user`
    username: String

    /// Trusted Action name, for example `get_pods`
    @required
    action: String

    /// Target cluster identifier, for example `id-12345`
    @required
    target_cluster: String

    scope: Scope

    type: ActionType

    /// Associated Jira ticket, for example `ROSAENG-1234`
    jira: String

    approval_state: ApprovalState

    @required
    status: ExecutionStatus

    /// Git SHA of TA definition, for example `a1b2c3d`
    revision: String

    /// Parameters passed at submission time
    params: ExecutionParams

    /// Dispatch resource name, for example `ta-fa65418c-...`
    manifest_work_name: String

    /// Whether this was a dry-run execution
    dry_run: Boolean

    /// Whether safety checks were bypassed
    force: Boolean

    /// When the execution was requested
    @required
    created_at: DateTime

    /// Last time the execution record changed
    @required
    updated_at: DateTime

    /// When the reconciler detected both Jobs done
    completed_at: DateTime

    /// Runner Job wall-clock time in seconds
    runner_seconds: Integer

    /// Time from runner completion to uploader completion in seconds
    upload_seconds: Integer

    /// Total wall-clock time (completed_at - created_at) in seconds
    duration_seconds: Integer

    @jsonName("_links")
    links: ExecutionLinks
}

list Executions {
    member: Execution
}

structure ExecutionList {
    @required
    items: Executions

    /// Total number of matching executions
    @required
    total: Integer

    /// Current page number
    @required
    page: Integer

    /// Max results per page
    @required
    limit: Integer

    /// Whether more results are available
    @required
    has_more: Boolean
}

structure ExecutionRequest {
    /// Target cluster identifier, for example `id-12345`
    @required
    target_cluster: String

    /// Jira ticket reference; must match PROJECT-NUMBER format
    /// (e.g. ROSAENG-1234)
    @required
    jira: JiraTicket

    /// Key-value pairs of TA parameters (all values are strings), for example
    /// `{"namespace": "openshift-logging", "name": "collector-abc-123"}`
    params: ExecutionParams

    /// Bypass write cooldown and max-concurrent limits
    force: Boolean = false

    /// Execute the TA's dry_run_action instead (preview)
    dry_run: Boolean = false
}

structure ExecutionOutput {
    /// Execution message/logs, for example `listed 0 pods in kube-system`
    @required
    message: String

    /// Kube objects list
    @required
    resources: KubeObjectList

    @jsonName("_links")
    links: ExecutionOutputLinks
}

structure ExecutionLinks {
    @required
    self: HALLink

    output: HALLink
}

structure ExecutionOutputLinks {
    @required
    self: HALLink

    @required
    execution: HALLink
}

structure HALLink {
    /// Link target (URI)
    @required
    href: String

    templated: Boolean

    @required
    method: String
}

/// Lifecycle state of a Trusted Action execution
enum ExecutionStatus {
    PENDING = "pending"
    RUNNING = "running"
    SUCCEEDED = "succeeded"
    FAILED = "failed"
    TIMED_OUT = "timed_out"
}

/// Approval lifecycle for an execution
enum ApprovalState {
    NOT_REQUIRED = "not_required"
    PENDING = "pending"
    APPROVED = "approved"
    REJECTED = "rejected"
}

/// A boolean filter passed as the literal string "true" or "false"
enum BooleanString {
    TRUE = "true"
    FALSE = "false"
}

@pattern("^[A-Z]+-\\d+$")
string JiraTicket

/// Key-value pairs of Trusted Action parameters. All values are strings, for
/// example `{"namespace": "openshift-logging", "name": "collector-abc-123"}`.
map ExecutionParams {
    key: String
    value: String
}

/// An arbitrary Kubernetes object
map KubeObject {
    key: String
    value: Document
}

list KubeObjectList {
    member: KubeObject
}

@timestampFormat("date-time")
timestamp DateTime

// ---------------------------------------------------------------------------
// Audit shapes
// ---------------------------------------------------------------------------
structure AuditEntry {
    /// Unique audit entry ID (UUID)
    @required
    id: String

    /// OCM username of caller, for example `srep-user`
    @required
    username: String

    /// HTTP method
    @required
    method: HttpMethod

    /// Full request URI (path + query parameters), for example
    /// `/api/v0/trusted-actions/get_pods/run`
    @required
    path: String

    /// TA name (populated for POST /run calls; empty otherwise)
    action: String

    /// Target cluster (populated for POST /run calls; empty otherwise)
    target_cluster: String

    /// Execution ID. For POST /run: the created ID. For GET /runs/{id}: the
    /// accessed ID. Empty otherwise.
    execution_id: String

    /// Jira ticket (populated for POST /run calls; empty otherwise)
    jira: String

    /// Approval state at time of POST (populated for POST /run calls; empty
    /// otherwise)
    approval_state: String

    /// HTTP response status code
    @required
    status_code: Integer

    /// When the API call was made (nanosecond precision), for example
    /// `2026-06-12T10:00:00.123456789Z`
    @required
    timestamp: DateTime
}

list AuditEntryList {
    member: AuditEntry
}

structure AuditList {
    /// Always "AuditList"
    @required
    kind: AuditListKind

    /// Audit log entries (sorted by timestamp descending)
    @required
    items: AuditEntryList

    /// Total number of matching audit entries
    @required
    total: Integer

    /// Current page number
    @required
    page: Integer

    /// Max results per page
    @required
    limit: Integer

    /// Whether more results are available
    @required
    has_more: Boolean
}

enum AuditListKind {
    AUDIT_LIST = "AuditList"
}

enum HttpMethod {
    GET
    POST
}

// ---------------------------------------------------------------------------
// Errors
// ---------------------------------------------------------------------------
/// The body of every error response
structure Error {
    /// Always "Error"
    @required
    kind: ErrorKind

    /// Machine-readable error code, for example `invalid-params`
    @required
    code: String

    /// Human-readable error message, for example
    /// `specify namespace or set all_namespaces=true`
    @required
    reason: String
}

enum ErrorKind {
    ERROR = "Error"
}

/// Invalid request
@error("client")
@httpError(400)
structure BadRequestError {
    @required
    @httpPayload
    body: Error
}

/// The requested Trusted Action, execution, or output was not found, or audit
/// logging is not enabled
@error("client")
@httpError(404)
structure NotFoundError {
    @required
    @httpPayload
    body: Error
}

/// Rate limited (write cooldown or max concurrent)
@error("client")
@httpError(429)
structure RateLimitedError {
    @required
    @httpPayload
    body: Error
}

/// Internal server error
@error("server")
@httpError(500)
structure InternalError {
    @required
    @httpPayload
    body: Error
}

/// Dispatch failed
@error("server")
@httpError(502)
structure DispatchError {
    @required
    @httpPayload
    body: Error
}
