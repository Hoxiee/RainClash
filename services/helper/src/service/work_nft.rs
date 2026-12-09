use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;

type Objects = BTreeMap<(String, String), Value>;

pub(super) fn fingerprint(bytes: &[u8], echo: bool, table: &str) -> Result<[u8; 32], String> {
    let value: Value = serde_json::from_slice(bytes).map_err(|e| e.to_string())?;
    let mut objects = Objects::new();
    let mut rules = BTreeMap::<String, Vec<Value>>::new();
    for item in value["nftables"]
        .as_array()
        .ok_or("invalid nftables response")?
    {
        if item.get("metainfo").is_some() {
            continue;
        }
        let item = if echo {
            if item
                .get("delete")
                .is_some_and(|v| v["table"]["name"] == table)
            {
                objects.clear();
                rules.clear();
                continue;
            }
            item.get("add")
                .ok_or("unexpected nftables transaction event")?
        } else {
            item
        };
        let (kind, value) = item
            .as_object()
            .and_then(|o| o.iter().next())
            .ok_or("missing nftables object")?;
        if echo && kind == "table" {
            objects.clear();
            rules.clear();
        }
        let mut fields = value
            .as_object()
            .cloned()
            .ok_or("invalid nftables object")?;
        fields.remove("handle");
        if fields.get("family") != Some(&json!("inet"))
            || fields.get(if kind == "table" { "name" } else { "table" }) != Some(&json!(table))
        {
            return Err("unexpected nftables scope".into());
        }
        if kind == "rule" {
            let chain = name(&fields, "chain")?.to_owned();
            rules.entry(chain).or_default().push(Value::Object(fields));
            continue;
        }
        let name = name(&fields, "name")?.to_owned();
        if kind == "element" && echo {
            let set = objects
                .get_mut(&("set".into(), name))
                .ok_or("unknown nftables set")?;
            let values = fields.get("elem").ok_or("missing nftables element")?;
            let entries = set
                .as_object_mut()
                .ok_or("invalid set")?
                .entry("elem")
                .or_insert(json!([]))
                .as_array_mut()
                .ok_or("invalid set elements")?;
            if let Some(list) = values.get("set").and_then(Value::as_array) {
                entries.extend_from_slice(list);
            } else {
                entries.push(values.clone());
            }
        } else if !matches!(kind.as_str(), "table" | "chain" | "set")
            || objects
                .insert((kind.clone(), name), Value::Object(fields))
                .is_some()
        {
            return Err("unexpected or duplicate nftables object".into());
        }
    }
    if !objects.contains_key(&("table".into(), table.into())) || rules.is_empty() {
        return Err("missing nftables table or rules".into());
    }
    let objects: Vec<_> = objects.into_iter().collect();
    Ok(Sha256::digest(serde_json::to_vec(&(objects, rules)).map_err(|e| e.to_string())?).into())
}

fn name<'a>(fields: &'a Map<String, Value>, key: &str) -> Result<&'a str, String> {
    fields
        .get(key)
        .and_then(Value::as_str)
        .ok_or_else(|| format!("missing nftables {key}"))
}
