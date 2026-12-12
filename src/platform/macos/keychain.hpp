#pragma once

#include <cstddef>
#include <cstdint>

namespace rova {

// label is what Keychain Access shows as the item name; nullptr keeps the service name.
bool keychain_store(const char* service, const char* account, const char* label, const void* secret, size_t len);
int64_t keychain_load(const char* service, const char* account, void* out, size_t cap);
bool keychain_delete(const char* service, const char* account);

}  // namespace rova
