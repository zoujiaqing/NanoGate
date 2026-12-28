"""V032 route payloads for isolated live rehearsals. Keep aliases and explicit model costs."""
from urllib.parse import quote


def serving_routes(admin, model):
    rows = admin("GET", "/gateway/channel/model-routes?model=" + quote(model, safe=""))
    routes = {}
    for row in rows:
        if row["serving"]:
            if not row.get("costDiscount"):
                raise ValueError(f"Cannot restore missing rate for {row['name']} / {model}")
            routes[row["channelId"]] = {
                "channelId": row["channelId"], "upstreamModel": row.get("upstreamModel"),
                "costDiscount": row["costDiscount"],
            }
    return rows, routes


def save_routes(admin, model, routes):
    admin("PUT", "/gateway/channel/model-routes", {"model": model, "routes": list(routes)})


def temporary_discount(admin, model, names, discount):
    rows, original = serving_routes(admin, model)
    selected = {r["channelId"] for r in rows if r["serving"] and r["name"] in names}
    if not selected:
        raise ValueError(f"No selected routes serving {model}")
    # The endpoint replaces the whole route set atomically, so retain all other routes.
    save_routes(admin, model, [dict(r, costDiscount=discount) if cid in selected else r
                               for cid, r in original.items()])
    return original
