#include "keychain.hpp"

#import <Foundation/Foundation.h>
#import <Security/Security.h>

#include <cstring>

namespace rova {

// Nil for NULL or invalid UTF-8, which a dictionary literal would otherwise turn into an exception.
static NSMutableDictionary* base_query(const char* service, const char* account) {
    NSString* service_name = service ? [NSString stringWithUTF8String:service] : nil;
    NSString* account_name = account ? [NSString stringWithUTF8String:account] : nil;
    if (!service_name || !account_name) {
        return nil;
    }
    return [@{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: service_name,
        (__bridge id)kSecAttrAccount: account_name,
    } mutableCopy];
}

bool keychain_store(const char* service, const char* account, const char* label, const void* secret, size_t len) {
    @autoreleasepool {
        NSMutableDictionary* query = base_query(service, account);
        NSString* label_text = label ? [NSString stringWithUTF8String:label] : nil;
        if (!query || (!secret && len > 0) || (label && !label_text)) {
            return false;
        }
        NSData* data = [NSData dataWithBytes:secret length:len];
        NSMutableDictionary* update = [@{(__bridge id)kSecValueData: data} mutableCopy];
        if (label_text) {
            update[(__bridge id)kSecAttrLabel] = label_text;
        }
        OSStatus status = SecItemUpdate((__bridge CFDictionaryRef)query, (__bridge CFDictionaryRef)update);
        if (status == errSecItemNotFound) {
            NSMutableDictionary* add = base_query(service, account);
            [add addEntriesFromDictionary:update];
            add[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleWhenUnlocked;
            status = SecItemAdd((__bridge CFDictionaryRef)add, nullptr);
        }
        return status == errSecSuccess;
    }
}

int64_t keychain_load(const char* service, const char* account, void* out, size_t cap) {
    @autoreleasepool {
        NSMutableDictionary* query = base_query(service, account);
        if (!query) {
            return -1;
        }
        query[(__bridge id)kSecReturnData] = @YES;
        query[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitOne;
        CFTypeRef result = nullptr;
        if (SecItemCopyMatching((__bridge CFDictionaryRef)query, &result) != errSecSuccess || !result) {
            return -1;
        }
        NSData* data = (__bridge_transfer NSData*)result;
        size_t n = data.length;
        if (n > cap) {
            return -1;
        }
        memcpy(out, data.bytes, n);
        return static_cast<int64_t>(n);
    }
}

bool keychain_delete(const char* service, const char* account) {
    @autoreleasepool {
        NSMutableDictionary* query = base_query(service, account);
        if (!query) {
            return false;
        }
        OSStatus status = SecItemDelete((__bridge CFDictionaryRef)query);
        return status == errSecSuccess || status == errSecItemNotFound;
    }
}

}  // namespace rova
