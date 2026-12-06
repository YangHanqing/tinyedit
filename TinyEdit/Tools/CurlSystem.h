#include <curl/curl.h>
#include <stdbool.h>

/// A single HTTP(S) request. The caller owns the lists and buffers through the call.
CURLcode TinyEditCurlPerform(const char *url, const char *method, const void *body, size_t bodyLength,
                             struct curl_slist *headers, struct curl_slist *resolve, struct curl_slist *connectTo,
                             long timeoutMS, void *context, curl_write_callback write, curl_write_callback header,
                             curl_xferinfo_callback progress, struct curl_slist **responseDetails);
