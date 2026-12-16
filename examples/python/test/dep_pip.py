import requests


def fetch(url: str) -> int:
    return requests.get(url, timeout=1).status_code
