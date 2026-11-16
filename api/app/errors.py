class ApiError(Exception):
    def __init__(self, status: int, code: str, message: str):
        super().__init__(message)
        self.status, self.code, self.message = status, code, message


class PolicyUnavailable(ApiError):
    def __init__(self):
        super().__init__(503, "policy-unavailable", "The access policy service is unavailable, so the request was refused.")


class AuditUnavailable(ApiError):
    def __init__(self):
        super().__init__(503, "audit-unavailable", "The audit log could not record this request, so no data was returned.")
