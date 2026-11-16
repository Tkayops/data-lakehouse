"""Policy enforcement point: asks OPA and fails closed."""
import httpx

from .config import Settings
from .errors import PolicyUnavailable
from .metrics import DECISIONS, POLICY_ERRORS


class Policy:
    def __init__(self, s: Settings):
        self.url = s.opa_url
        self.http = httpx.AsyncClient(timeout=s.opa_timeout_s)

    async def decide(self, input_: dict, count: bool = True) -> dict:
        """count=False is the health check: it neither counts decisions nor raises the refused-request alarm."""
        result = None
        for attempt in (1, 2):  # one retry on a timeout; a decision is a pure read, so retrying is safe
            try:
                r = await self.http.post(self.url, json={"input": input_})
                r.raise_for_status()
                result = r.json().get("result")
                break
            except httpx.TimeoutException:
                if attempt == 2:
                    break
            except (httpx.HTTPError, ValueError):
                break
        if not isinstance(result, dict) or "allow" not in result:
            if count:
                POLICY_ERRORS.inc()
            raise PolicyUnavailable()
        if count:
            DECISIONS.labels("true" if result["allow"] else "false").inc()
        return result

    async def close(self):
        await self.http.aclose()
