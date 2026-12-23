use anyhow::{bail, Result};
use mlua::{Lua, LuaSerdeExt, Table, Value as LuaValue};
use serde_json::Value as JsonValue;

const GLOBAL_TABLE_NAME: &str = "archdevel";
const FORBIDDEN_INI_NAME_CHARS: &[char] = &['\n', '\r', '[', ']', '='];
const FORBIDDEN_INI_VALUE_CHARS: &[char] = &['\n', '\r'];


pub fn register_serializer_helpers(lua_runtime: &Lua) -> Result<()> {
    let archdevel_table: Table = lua_runtime
        .globals()
        .get(GLOBAL_TABLE_NAME)
        .map_err(|lua_error| anyhow::anyhow!("Lua global `archdevel` table missing: {lua_error}"))?;

    let to_json_function = lua_runtime
        .create_function(
            |lua_context, (input_value, optional_options): (LuaValue, Option<Table>)| {
                let json_value: JsonValue = lua_context.from_value(input_value)?;
                let mut should_pretty_print = true;
                if let Some(options_table) = optional_options {
                    if let Some(pretty_flag) = options_table.get::<Option<bool>>("pretty")? {
                        should_pretty_print = pretty_flag;
                    }
                }
                let serialized_text = serialize_value_to_json(&json_value, should_pretty_print)
                    .map_err(mlua::Error::external)?;
                Ok(serialized_text)
            },
        )
        .map_err(|lua_error| {
            anyhow::anyhow!("failed to create archdevel.to_json helper: {lua_error}")
        })?;

    let to_ini_function = lua_runtime
        .create_function(|lua_context, input_value: LuaValue| {
            let json_value: JsonValue = lua_context.from_value(input_value)?;
            let serialized_text =
                serialize_value_to_ini(&json_value).map_err(mlua::Error::external)?;
            Ok(serialized_text)
        })
        .map_err(|lua_error| {
            anyhow::anyhow!("failed to create archdevel.to_ini helper: {lua_error}")
        })?;

    let to_toml_function = lua_runtime
        .create_function(|lua_context, input_value: LuaValue| {
            let json_value: JsonValue = lua_context.from_value(input_value)?;
            let serialized_text =
                serialize_value_to_toml(&json_value).map_err(mlua::Error::external)?;
            Ok(serialized_text)
        })
        .map_err(|lua_error| {
            anyhow::anyhow!("failed to create archdevel.to_toml helper: {lua_error}")
        })?;

    archdevel_table
        .set("to_json", to_json_function)
        .map_err(|lua_error| {
            anyhow::anyhow!("failed to register archdevel.to_json: {lua_error}")
        })?;
    archdevel_table
        .set("to_ini", to_ini_function)
        .map_err(|lua_error| anyhow::anyhow!("failed to register archdevel.to_ini: {lua_error}"))?;
    archdevel_table
        .set("to_toml", to_toml_function)
        .map_err(|lua_error| {
            anyhow::anyhow!("failed to register archdevel.to_toml: {lua_error}")
        })?;

    Ok(())
}


pub fn serialize_value_to_json(root_value: &JsonValue, should_pretty_print: bool) -> Result<String> {
    if should_pretty_print {
        let mut pretty_text = serde_json::to_string_pretty(root_value)?;
        pretty_text.push('\n');
        Ok(pretty_text)
    } else {
        Ok(serde_json::to_string(root_value)?)
    }
}


fn validate_ini_name(candidate_name: &str, name_kind: &str) -> Result<()> {
    if candidate_name.is_empty() {
        bail!("INI {name_kind} cannot be empty");
    }
    if candidate_name.contains(FORBIDDEN_INI_NAME_CHARS) {
        bail!("INI {name_kind} `{candidate_name}` contains forbidden characters");
    }
    Ok(())
}


fn format_ini_scalar(scalar_value: &JsonValue, key_name: &str) -> Result<String> {
    match scalar_value {
        JsonValue::String(string_value) => {
            if string_value.contains(FORBIDDEN_INI_VALUE_CHARS) {
                bail!("INI value for key `{key_name}` cannot contain newline characters");
            }
            Ok(string_value.clone())
        }
        JsonValue::Bool(boolean_value) => Ok(boolean_value.to_string()),
        JsonValue::Number(number_value) => Ok(number_value.to_string()),
        JsonValue::Null => bail!("INI value for key `{key_name}` cannot be null"),
        JsonValue::Array(_) | JsonValue::Object(_) => {
            bail!("INI value for key `{key_name}` must be a scalar")
        }
    }
}


fn write_ini_table(
    output_text: &mut String,
    section_path: &[String],
    object_map: &serde_json::Map<String, JsonValue>,
) -> Result<()> {
    let mut scalar_lines = Vec::new();
    let mut nested_sections = Vec::new();

    for (entry_key, entry_value) in object_map {
        validate_ini_name(entry_key, "key")?;
        match entry_value {
            JsonValue::Object(nested_object) => {
                nested_sections.push((entry_key.clone(), nested_object));
            }
            JsonValue::Array(array_items) => {
                for array_item in array_items {
                    let formatted_scalar = format_ini_scalar(array_item, entry_key)?;
                    scalar_lines.push(format!("{entry_key} = {formatted_scalar}"));
                }
            }
            scalar_value => {
                let formatted_scalar = format_ini_scalar(scalar_value, entry_key)?;
                scalar_lines.push(format!("{entry_key} = {formatted_scalar}"));
            }
        }
    }

    if !section_path.is_empty() && (!scalar_lines.is_empty() || nested_sections.is_empty()) {
        if !output_text.is_empty() {
            output_text.push('\n');
        }
        let section_header = section_path.join(".");
        output_text.push('[');
        output_text.push_str(&section_header);
        output_text.push_str("]\n");
    }

    for scalar_line in scalar_lines {
        output_text.push_str(&scalar_line);
        output_text.push('\n');
    }

    for (nested_section_name, nested_object) in nested_sections {
        validate_ini_name(&nested_section_name, "section name")?;
        let mut child_section_path = section_path.to_vec();
        child_section_path.push(nested_section_name);
        write_ini_table(output_text, &child_section_path, nested_object)?;
    }

    Ok(())
}


pub fn serialize_value_to_ini(root_value: &JsonValue) -> Result<String> {
    let Some(root_object) = root_value.as_object() else {
        bail!("archdevel.to_ini expects a table at the top level");
    };
    let mut output_text = String::new();
    write_ini_table(&mut output_text, &[], root_object)?;
    Ok(output_text)
}


fn is_toml_bare_key(candidate_key: &str) -> bool {
    !candidate_key.is_empty()
        && candidate_key
            .chars()
            .all(|character| character.is_ascii_alphanumeric() || character == '_' || character == '-')
}


fn format_toml_key(candidate_key: &str) -> Result<String> {
    if is_toml_bare_key(candidate_key) {
        Ok(candidate_key.to_string())
    } else {
        Ok(serde_json::to_string(candidate_key)?)
    }
}


fn is_toml_array_of_tables(candidate_value: &JsonValue) -> bool {
    let Some(array_items) = candidate_value.as_array() else {
        return false;
    };
    !array_items.is_empty() && array_items.iter().all(JsonValue::is_object)
}


fn format_toml_inline_value(inline_value: &JsonValue, context_name: &str) -> Result<String> {
    match inline_value {
        JsonValue::String(string_value) => Ok(serde_json::to_string(string_value)?),
        JsonValue::Bool(boolean_value) => Ok(boolean_value.to_string()),
        JsonValue::Number(number_value) => Ok(number_value.to_string()),
        JsonValue::Null => bail!("TOML value for `{context_name}` cannot be null"),
        JsonValue::Array(array_items) => {
            let mut formatted_items = Vec::new();
            for array_item in array_items {
                formatted_items.push(format_toml_inline_value(array_item, context_name)?);
            }
            Ok(format!("[{}]", formatted_items.join(", ")))
        }
        JsonValue::Object(object_map) => {
            let mut formatted_entries = Vec::new();
            for (entry_key, entry_value) in object_map {
                let formatted_key = format_toml_key(entry_key)?;
                let formatted_value = format_toml_inline_value(entry_value, entry_key)?;
                formatted_entries.push(format!("{formatted_key} = {formatted_value}"));
            }
            Ok(format!("{{ {} }}", formatted_entries.join(", ")))
        }
    }
}


fn write_toml_table(
    output_text: &mut String,
    table_path: &[String],
    object_map: &serde_json::Map<String, JsonValue>,
) -> Result<()> {
    let mut inline_entries = Vec::new();
    let mut child_tables = Vec::new();
    let mut array_of_tables_entries = Vec::new();

    for (entry_key, entry_value) in object_map {
        let formatted_key = format_toml_key(entry_key)?;
        if let Some(child_object) = entry_value.as_object() {
            child_tables.push((formatted_key, child_object));
        } else if is_toml_array_of_tables(entry_value) {
            if let Some(table_items) = entry_value.as_array() {
                array_of_tables_entries.push((formatted_key, table_items));
            }
        } else {
            let formatted_value = format_toml_inline_value(entry_value, entry_key)?;
            inline_entries.push(format!("{formatted_key} = {formatted_value}"));
        }
    }

    for inline_entry in inline_entries {
        output_text.push_str(&inline_entry);
        output_text.push('\n');
    }

    for (child_key, child_object) in child_tables {
        let mut child_path = table_path.to_vec();
        child_path.push(child_key);
        if !output_text.is_empty() && !output_text.ends_with("\n\n") {
            output_text.push('\n');
        }
        output_text.push('[');
        output_text.push_str(&child_path.join("."));
        output_text.push_str("]\n");
        write_toml_table(output_text, &child_path, child_object)?;
    }

    for (array_key, table_items) in array_of_tables_entries {
        let mut array_table_path = table_path.to_vec();
        array_table_path.push(array_key);
        let full_header = array_table_path.join(".");
        for table_item in table_items {
            let Some(item_object) = table_item.as_object() else {
                bail!("TOML array-of-tables entry under `{full_header}` must be a table");
            };
            if !output_text.is_empty() && !output_text.ends_with("\n\n") {
                output_text.push('\n');
            }
            output_text.push_str("[[");
            output_text.push_str(&full_header);
            output_text.push_str("]]\n");
            write_toml_table(output_text, &array_table_path, item_object)?;
        }
    }

    Ok(())
}


pub fn serialize_value_to_toml(root_value: &JsonValue) -> Result<String> {
    let Some(root_object) = root_value.as_object() else {
        bail!("archdevel.to_toml expects a table at the top level");
    };
    let mut output_text = String::new();
    write_toml_table(&mut output_text, &[], root_object)?;
    Ok(output_text)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;


    #[test]
    fn serializes_json_pretty_and_compact() {
        let sample_value = json!({
            "enabled": true,
            "count": 3,
        });

        let pretty_output = serialize_value_to_json(&sample_value, true).unwrap();
        assert!(pretty_output.contains('\n'));
        assert!(pretty_output.ends_with('\n'));
        assert!(pretty_output.contains("  \"enabled\": true"));

        let compact_output = serialize_value_to_json(&sample_value, false).unwrap();
        assert!(!compact_output.contains('\n'));
        assert_eq!(compact_output, "{\"count\":3,\"enabled\":true}");
    }


    #[test]
    fn serializes_ini_with_sections_nested_tables_and_repeated_keys() {
        let sample_value = json!({
            "global_flag": true,
            "main": {
                "font": "monospace:size=11",
                "tag": ["alpha", "beta"],
                "nested": {
                    "retries": 2,
                },
            },
        });

        let ini_output = serialize_value_to_ini(&sample_value).unwrap();
        let expected_output = "\
global_flag = true

[main]
font = monospace:size=11
tag = alpha
tag = beta

[main.nested]
retries = 2
";
        assert_eq!(ini_output, expected_output);
    }


    #[test]
    fn rejects_invalid_ini_inputs() {
        let newline_value = json!({ "section": { "key": "line1\nline2" } });
        assert!(serialize_value_to_ini(&newline_value).is_err());

        let bad_section_value = json!({ "bad[name]": { "key": "value" } });
        assert!(serialize_value_to_ini(&bad_section_value).is_err());

        let null_value = json!({ "section": { "key": null } });
        assert!(serialize_value_to_ini(&null_value).is_err());
    }


    #[test]
    fn serializes_toml_with_ordering_tables_escaping_and_table_arrays() {
        let sample_value = json!({
            "title": "hello \"world\"",
            "spaced key": [1, 2, 3],
            "terminal": {
                "vt": 1,
            },
            "default_session": {
                "command": "sway",
                "user": "admin",
            },
            "rule": [
                { "match": "foot", "opacity": 0.95 },
                { "match": "firefox", "opacity": 1.0 },
            ],
        });

        let toml_output = serialize_value_to_toml(&sample_value).unwrap();
        assert!(toml_output.contains("\"spaced key\" = [1, 2, 3]\n"));
        assert!(toml_output.contains("title = \"hello \\\"world\\\"\"\n"));
        assert!(toml_output.contains("[terminal]\nvt = 1\n"));
        assert!(toml_output.contains("[[rule]]\nmatch = \"foot\"\nopacity = 0.95\n"));
        assert!(toml_output.contains("[[rule]]\nmatch = \"firefox\"\nopacity = 1.0\n"));

        let title_position = toml_output.find("title = ").unwrap();
        let section_position = toml_output.find("[default_session]").unwrap();
        assert!(title_position < section_position);
    }


    #[test]
    fn rejects_null_values_in_toml() {
        let null_value = json!({ "terminal": { "vt": null } });
        assert!(serialize_value_to_toml(&null_value).is_err());
    }
}
