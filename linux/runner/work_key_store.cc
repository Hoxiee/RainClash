#include "work_key_store.h"

#include <libsecret/secret.h>

namespace {

const SecretSchema kWorkSchema = {
    APPLICATION_ID ".work",
    SECRET_SCHEMA_NONE,
    {{"reference", SECRET_SCHEMA_ATTRIBUTE_STRING}, {nullptr, {}}},
};

const gchar* string_arg(FlValue* args, const gchar* name) {
  FlValue* value = fl_value_lookup_string(args, name);
  return value && fl_value_get_type(value) == FL_VALUE_TYPE_STRING
             ? fl_value_get_string(value)
             : nullptr;
}

void storage_error(GTask* task) {
  g_task_return_new_error(task, G_IO_ERROR, G_IO_ERROR_FAILED,
                          "Work key store unavailable");
}

void run_request(GTask* task, gpointer source, gpointer, GCancellable*) {
  auto* call = FL_METHOD_CALL(source);
  const gchar* method = fl_method_call_get_name(call);
  FlValue* args = fl_method_call_get_args(call);
  const gchar* reference = string_arg(args, "key");
  const gchar* value = string_arg(args, "value");
  const bool write = g_str_equal(method, "write");
  const bool read = g_str_equal(method, "read");

  g_autoptr(GError) error = nullptr;
  g_autoptr(SecretService) service = secret_service_get_sync(
      SECRET_SERVICE_NONE, nullptr, &error);
  if (!service) return storage_error(task);

  g_autoptr(SecretCollection) collection = secret_collection_for_alias_sync(
      service, SECRET_COLLECTION_DEFAULT, SECRET_COLLECTION_NONE, nullptr,
      &error);
  if (!collection || secret_collection_get_locked(collection))
    return storage_error(task);

  g_autoptr(GHashTable) attributes = g_hash_table_new(g_str_hash, g_str_equal);
  g_hash_table_insert(attributes, const_cast<gchar*>("reference"),
                      const_cast<gchar*>(reference));
  auto flags = static_cast<SecretSearchFlags>(
      SECRET_SEARCH_ALL | (read ? SECRET_SEARCH_LOAD_SECRETS : 0));
  g_autolist(SecretItem) matches = secret_service_search_sync(
      service, &kWorkSchema, attributes, flags, nullptr, &error);
  if (error || (matches && matches->next)) return storage_error(task);

  auto* item = matches ? SECRET_ITEM(matches->data) : nullptr;
  if (item && secret_item_get_locked(item)) return storage_error(task);
  if (write) {
    if (item) return storage_error(task);
    g_autoptr(SecretValue) secret = secret_value_new(value, -1, "text/plain");
    if (!secret_service_store_sync(service, &kWorkSchema, attributes,
                                   SECRET_COLLECTION_DEFAULT,
                                   "RainClash work network", secret, nullptr,
                                   &error))
      return storage_error(task);
  } else if (item && read) {
    SecretValue* secret = secret_item_get_secret(item);
    if (!secret) return storage_error(task);
    g_task_return_pointer(task, secret, secret_value_unref);
    return;
  } else if (item && !secret_item_delete_sync(item, nullptr, &error)) {
    return storage_error(task);
  }
  g_task_return_pointer(task, nullptr, nullptr);
}

void finish_request(GObject* source, GAsyncResult* result, gpointer) {
  g_autoptr(GError) error = nullptr;
  g_autoptr(SecretValue) secret = static_cast<SecretValue*>(
      g_task_propagate_pointer(G_TASK(result), &error));
  const gchar* text = secret ? secret_value_get_text(secret) : nullptr;
  if (error || (secret && (!text || !g_utf8_validate(text, -1, nullptr)))) {
    fl_method_call_respond_error(FL_METHOD_CALL(source), "work_keystore",
                                 "Work key store unavailable", nullptr, nullptr);
    return;
  }
  g_autoptr(FlValue) value = text ? fl_value_new_string(text) : nullptr;
  fl_method_call_respond_success(FL_METHOD_CALL(source), value, nullptr);
}

void handle_request(FlMethodChannel*, FlMethodCall* call, gpointer) {
  const gchar* method = fl_method_call_get_name(call);
  const bool write = g_str_equal(method, "write");
  if (!write && !g_str_equal(method, "read") && !g_str_equal(method, "delete")) {
    fl_method_call_respond_not_implemented(call, nullptr);
    return;
  }
  FlValue* args = fl_method_call_get_args(call);
  if (!args || fl_value_get_type(args) != FL_VALUE_TYPE_MAP ||
      !string_arg(args, "key") || (write && !string_arg(args, "value"))) {
    fl_method_call_respond_error(call, "work_keystore", "Invalid request",
                                 nullptr, nullptr);
    return;
  }
  g_autoptr(GTask) task = g_task_new(call, nullptr, finish_request, nullptr);
  g_task_run_in_thread(task, run_request);
}

}  // namespace

void register_work_key_store(FlBinaryMessenger* messenger) {
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  g_autoptr(FlMethodChannel) channel = fl_method_channel_new(
      messenger, "com.rainclash/work-keystore", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(channel, handle_request, nullptr,
                                            nullptr);
}
