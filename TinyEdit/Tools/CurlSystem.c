#include "CurlSystem.h"
#include <arpa/inet.h>
#include <stdint.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>

/// Keep plain HTTP confined to local addresses, as with the app's URLSession policy.
static int localPeer(void *context, char *peer, char *local, int peerPort, int localPort) {
    (void)context;
    (void)local;
    (void)peerPort;
    (void)localPort;
    struct in_addr ipv4;
    struct in6_addr ipv6;
    if (inet_pton(AF_INET6, peer, &ipv6) == 1) {
        if (IN6_IS_ADDR_LOOPBACK(&ipv6) || IN6_IS_ADDR_LINKLOCAL(&ipv6) || (ipv6.s6_addr[0] & 0xfe) == 0xfc) {
            return CURL_PREREQFUNC_OK;
        }
        if (!IN6_IS_ADDR_V4MAPPED(&ipv6)) return CURL_PREREQFUNC_ABORT;
        memcpy(&ipv4, ipv6.s6_addr + 12, sizeof(ipv4));
    } else if (inet_pton(AF_INET, peer, &ipv4) != 1) {
        return CURL_PREREQFUNC_ABORT;
    }
    uint32_t address = ntohl(ipv4.s_addr);
    bool isLocal = (address >> 24) == 127 || (address >> 24) == 10 ||
        (address >> 20) == 0xac1 || (address >> 16) == 0xc0a8 || (address >> 16) == 0xa9fe;
    return isLocal ? CURL_PREREQFUNC_OK : CURL_PREREQFUNC_ABORT;
}

static CURLcode globalResult;
static pthread_once_t initializeOnce = PTHREAD_ONCE_INIT;

static void initializeCurl(void) {
    globalResult = curl_global_init(CURL_GLOBAL_DEFAULT);
}

CURLcode TinyEditCurlPerform(const char *url, const char *method, const void *body, size_t bodyLength,
                             struct curl_slist *headers, struct curl_slist *resolve, struct curl_slist *connectTo,
                             long timeoutMS, void *context, curl_write_callback write, curl_write_callback header,
                             curl_xferinfo_callback progress, struct curl_slist **responseDetails) {
    pthread_once(&initializeOnce, initializeCurl);
    if (globalResult != CURLE_OK) return globalResult;
    CURL *curl = curl_easy_init();
    if (!curl) return CURLE_FAILED_INIT;
    CURLcode result;

#define SET(option, value) do { result = curl_easy_setopt(curl, option, value); if (result != CURLE_OK) goto done; } while (0)
    SET(CURLOPT_URL, url);
    SET(CURLOPT_CUSTOMREQUEST, method);
    SET(CURLOPT_PROXY, "");
    SET(CURLOPT_PROTOCOLS_STR, "http,https");
    SET(CURLOPT_SSL_VERIFYPEER, 1L);
    SET(CURLOPT_SSL_VERIFYHOST, 2L);
    SET(CURLOPT_SSLVERSION, (long)CURL_SSLVERSION_TLSv1_2);
    SET(CURLOPT_NOSIGNAL, 1L);
    SET(CURLOPT_TIMEOUT_MS, timeoutMS);
    SET(CURLOPT_CONNECTTIMEOUT_MS, 30000L);
    SET(CURLOPT_LOW_SPEED_LIMIT, 1L);
    SET(CURLOPT_LOW_SPEED_TIME, 30L);
    SET(CURLOPT_HTTPHEADER, headers);
    SET(CURLOPT_RESOLVE, resolve);
    SET(CURLOPT_CONNECT_TO, connectTo);
    SET(CURLOPT_ACCEPT_ENCODING, "");
    SET(CURLOPT_WRITEFUNCTION, write);
    SET(CURLOPT_WRITEDATA, context);
    SET(CURLOPT_HEADERFUNCTION, header);
    SET(CURLOPT_HEADERDATA, context);
    SET(CURLOPT_NOPROGRESS, 0L);
    SET(CURLOPT_XFERINFOFUNCTION, progress);
    SET(CURLOPT_XFERINFODATA, context);
    if (strncmp(url, "http://", 7) == 0) {
        SET(CURLOPT_PREREQFUNCTION, localPeer);
    }
    if (strcmp(method, "HEAD") == 0) {
        SET(CURLOPT_NOBODY, 1L);
    } else if (body) {
        SET(CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)bodyLength);
        SET(CURLOPT_POSTFIELDS, body);
    }
#undef SET

    result = curl_easy_perform(curl);
    if (result == CURLE_OK) {
        long status = 0;
        char *redirect = NULL;
        curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &status);
        curl_easy_getinfo(curl, CURLINFO_REDIRECT_URL, &redirect);
        char code[32];
        snprintf(code, sizeof(code), "%ld", status);
        *responseDetails = curl_slist_append(NULL, code);
        if (!*responseDetails) {
            result = CURLE_OUT_OF_MEMORY;
        } else if (redirect) {
            struct curl_slist *next = curl_slist_append(*responseDetails, redirect);
            if (!next) result = CURLE_OUT_OF_MEMORY;
        }
    }

done:
    curl_easy_cleanup(curl);
    return result;
}
