"""Set or report the OLS Chat service image."""

import json
import subprocess
import sys

APP = "deployment/lightspeed-app-server"
OPERATOR = "lightspeed-operator-controller-manager"
SERVICE = "lightspeed-service-api"


def oc(*args: str, timeout: int = 30) -> str:
    return subprocess.check_output(
        ["oc", "-n", "openshift-lightspeed", *args], text=True, timeout=timeout
    ).strip()


def get(resource: str) -> dict:
    return json.loads(oc("get", resource, "-o", "json"))


def operator_csv() -> str:
    labels = get(f"deployment/{OPERATOR}")["metadata"]["labels"]
    return "csv/" + labels["olm.owner"]


def image_patch(csv: dict, image: str) -> list[dict]:
    """Find the service argument and guard against concurrent changes."""
    matches = []
    for i, deployment in enumerate(csv["spec"]["install"]["spec"]["deployments"]):
        if deployment["name"] != OPERATOR:
            continue
        for j, container in enumerate(deployment["spec"]["template"]["spec"]["containers"]):
            for k, arg in enumerate(container.get("args", [])):
                if arg.startswith("--service-image="):
                    path = f"/spec/install/spec/deployments/{i}/spec/template/spec/containers/{j}/args/{k}"
                    matches.append((path, arg))
    if len(matches) != 1:
        raise SystemExit("ERROR: Expected one --service-image argument in the OLS operator CSV.")
    path, old = matches[0]
    new = "--service-image=" + image
    if old == new:
        return []
    return [
        {"op": "test", "path": path, "value": old},
        {"op": "replace", "path": path, "value": new},
    ]


def default_image(csv: dict) -> str:
    for item in csv["spec"].get("relatedImages", []):
        if item.get("name") == SERVICE and item.get("image"):
            return item["image"]
    raise ValueError("No default lightspeed-service-api image in the operator CSV.")


def deploy(image: str) -> None:
    resource = operator_csv()
    csv = get(resource)
    if image == "default":
        image = default_image(csv)
    patch = image_patch(csv, image)
    if patch:
        print(oc("patch", resource, "--type=json", "-p", json.dumps(patch)))
    selector = f'{{.spec.template.spec.containers[?(@.name=="{SERVICE}")].image}}'
    print(oc("wait", APP, f"--for=jsonpath={selector}={image}", "--timeout=480s", timeout=510))


def describe() -> str:
    containers = get(APP)["spec"]["template"]["spec"]["containers"]
    image = next(c["image"] for c in containers if c["name"] == SERVICE)
    try:
        default = default_image(get(operator_csv()))
    except (KeyError, ValueError, StopIteration, subprocess.SubprocessError):
        return image + " (operator default unknown)"
    return image + (" (default)" if image == default else " (custom)")


if __name__ == "__main__":
    try:
        if len(sys.argv) == 2:
            deploy(sys.argv[1])
        else:
            print(describe())
    except (KeyError, ValueError, StopIteration, subprocess.SubprocessError) as error:
        sys.exit(f"ERROR: Cannot read or update the OLS Chat image: {error}")
