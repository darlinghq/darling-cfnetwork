project(cfnetwork)

include(darling_framework)

remove_sdk_framework(CFNetwork)

set(CMAKE_C_FLAGS "${CMAKE_C_FLAGS} -include ${CMAKE_SOURCE_DIR}/src/external/corefoundation/macros.h \
	-include ${CMAKE_SOURCE_DIR}/src/external/corefoundation/CoreFoundation_Prefix.h")
set(CMAKE_CXX_FLAGS "${CMAKE_CXX_FLAGS} \
	-include ${CMAKE_SOURCE_DIR}/src/external/corefoundation/macros.h \
	-include ${CMAKE_SOURCE_DIR}/src/external/corefoundation/CoreFoundation_Prefix.h")

add_definitions(-nostdinc -w -DOBJC_OLD_DISPATCH_PROTOTYPES=1)
add_compile_definitions(
	INCLUDE_OBJC
	DEPLOYMENT_TARGET_MACOSX=1
	__CONSTANT_CFSTRINGS__=1
	__CONSTANT_STRINGS__=1
)

include_directories(
	${CMAKE_CURRENT_SOURCE_DIR}
	${CMAKE_CURRENT_SOURCE_DIR}/SharedCode
	${CMAKE_CURRENT_SOURCE_DIR}/Proxies
	${CMAKE_CURRENT_SOURCE_DIR}/HTTP
	${CMAKE_CURRENT_SOURCE_DIR}/HTTP/SPNEGO
	${CMAKE_CURRENT_SOURCE_DIR}/Headers
	${CMAKE_CURRENT_SOURCE_DIR}/Utils
	${CMAKE_CURRENT_SOURCE_DIR}/../include
	${CMAKE_CURRENT_SOURCE_DIR}/../include/CFNetwork
	${CMAKE_CURRENT_SOURCE_DIR}/../private_include
	${CMAKE_CURRENT_SOURCE_DIR}/../private_include/CFNetwork
	${CMAKE_SOURCE_DIR}/src/external/corefoundation
	${CMAKE_SOURCE_DIR}/src/external/security/OSX/libsecurity_ssl/lib
	${CMAKE_SOURCE_DIR}/src/external/security/darling/include/macOS
	${CMAKE_SOURCE_DIR}/src/external/foundation/internal_include
	${CMAKE_SOURCE_DIR}/src/external/curl/curl/include
)

set(cfnetwork_sources
	resolv_stub.c
	Stream/CFSocketStream.c
	SharedCode/CFNetworkSchedule.c
	SharedCode/CFNetworkThreadSupport.c
	SharedCode/CFServer.c
	SharedCode/CFNetConnection.c
	SharedCode/CFError.c
	# JavaScriptGlue.c
	CFProxySupport.c
	URL/CFURLConnection.c
	URL/CFURLProtectionSpace.c
	URL/CFCachedURLResponse.c
	URL/CFURLCache.c
	URL/CFURLResponse.c
	URL/_CFURLAccess.c
	URL/CFURLAuthChallenge.c
	URL/CFURLRequest.c
	URL/CFURLStorageSession.c
	URL/CFNSURLConnection.m
	HTTP/CFHTTPServer.c
	HTTP/CFHTTPMessage.c
	HTTP/CFHTTPVersions.c
	HTTP/CFHTTPStream.c
	# HTTP/SPNEGO/spnegoKrb.cpp
	# HTTP/SPNEGO/spnegoDER.cpp
	# HTTP/SPNEGO/spnegoBlob.cpp
	HTTP/CFHTTPFilter.c
	#HTTP/NTLM/NtlmGenerator.cpp
	#HTTP/NTLM/ntlmBlobPriv.cpp
	HTTP/CFHTTPAuthentication.c
	HTTP/CFHTTPConnection.c
	HTTP/CFNetworkConnectionCacheLimits.c
	CFNetServices.c # requires Bonjour
	Host/CFHost.c
	Host/CFHostPublicSuffix.c
	Proxies/ProxySupport.c
	Cookies/CFHTTPCookie.c
	Cookies/CFHTTPCookieStorage.c
	Utils/CFHTTPUtils.c
	Utils/CFFSUtils.c
	Utils/CFRuntimeUtils.c
	FTP/CFFTPStream.c
	#NetDiagnostics/CFNetDiagnosticsProtocolUser.c
	#NetDiagnostics/CFNetDiagnostics.c
	#NetDiagnostics/CFNetDiagnosticPing.c
	CFNetwork.c
	CFNetworkATS.c
	#libresolv.c
	#NetServices/DeprecatedDNSServiceDiscovery.c
	#NetServices/CFNetServices.c
	#NetServices/CFNetServiceMonitor.c
	#NetServices/CFNetServiceBrowser.c
	#security_cdsa_utils.c
	constants.m

	URL/NSURLAuthenticationChallenge.m
	URL/NSURLCache.m
	URL/NSURLConnection.m
	URL/CFURLCredential.m
	URL/NSURLCredential.m
	URL/NSURLCredentialStorage.m
	URL/NSURLDownload.m
	URL/NSURLProtectionSpace.m
	URL/NSURLProtocol.m
	URL/NSURLRequest.m
	URL/NSURLResponse.m
	URL/NSURLSession.m
	URL/NSHSTSStorage.m
	URL/NSCFURLSession.m
	URL/NSURLSessionCurl.m
	URL/NSURLSessionUploadStream.c
	URL/NSURLSessionTLS.c
	URL/NSURLSessionHTTPAuth.c
	URL/NSCFURLSessionWebSocketTask.m
	URL/NSCFURLSessionStreamTask.m
	URL/NSURLSessionWebSocketFrame.c
	URL/NSURLSessionCurlErrors.m

	HTTP/NSHTTPCookie.m
	HTTP/NSHTTPCookieStorage.m
)

set(DYLIB_COMPAT_VERSION "1.0.0")
set(DYLIB_CURRENT_VERSION "807.0.4")

set(FRAMEWORK_VERSION "A")

generate_sdk_framework(CFNetwork
    VERSION ${FRAMEWORK_VERSION}
    HEADER "../darling-framework/include/CFNetwork"
)

add_framework(CFNetwork
	FAT
	#CIRCULAR # force it to be circular
	CURRENT_VERSION
	SOURCES
		${cfnetwork_sources}
	VERSION ${FRAMEWORK_VERSION}
	DEPENDENCIES
		system
		CoreFoundation
		z
		objc
		icucore
		SystemConfiguration
	CIRCULAR_DEPENDENCIES
		Security
	RESOURCES
		# Mozilla's Public Suffix List (MPL 2.0), for _CFHostIsDomainTopLevel
		public_suffix_list.dat Resources/public_suffix_list.dat

	# can't do it like this; Foundation segfaults ld when created as a flat namespace, so it can't be circular
	#UPWARD_DEPENDENCIES
	#	Foundation
	LINK_FLAGS
		# macOS's CFNetwork exports the classes NSHost, NSNetService and NSNetServiceBrowser, which are implemented
		# in Foundation here. The fragile i386 runtime names class symbols differently.
		"-Wl,-upward_library,${CMAKE_BINARY_DIR}/src/external/foundation/Foundation \
		-Xarch_i386 -Wl,-reexported_symbols_list,${CMAKE_CURRENT_SOURCE_DIR}/reexport_foundation_i386.exp \
		-Xarch_x86_64 -Wl,-reexported_symbols_list,${CMAKE_CURRENT_SOURCE_DIR}/reexport_foundation.exp \
		-Xarch_arm64 -Wl,-reexported_symbols_list,${CMAKE_CURRENT_SOURCE_DIR}/reexport_foundation.exp"
)
add_dependencies(CFNetwork
	Foundation
)
# A change to the lists relinks CFNetwork.
set_property(TARGET CFNetwork APPEND PROPERTY LINK_DEPENDS
	${CMAKE_CURRENT_SOURCE_DIR}/reexport_foundation_i386.exp
	${CMAKE_CURRENT_SOURCE_DIR}/reexport_foundation.exp)

# The ppc slice (opt-in, see cmake/darling_ppc.cmake), as far as it goes: a library of the sources that existed on Mac OS X 10.5
# (the CF level API, NSURLRequest/NSURLConnection/NSHTTP* and the stream, host and cookie code); NSURLSession and what is built on
# libcurl are Mac OS X 10.9 and later. It links the ppc slices of the libraries it uses. Security's ppc slice has no TLS
# implementation yet: its SSL* functions report errSecUnimplemented.
if (DARLING_PPC)
	set(cfnetwork_ppc_sources ${cfnetwork_sources})
	list(FILTER cfnetwork_ppc_sources EXCLUDE REGEX "NSURLSession|NSCFURLSession|NSHSTSStorage|CFNetworkATS")
	set(ppc_cf_mirror "${CMAKE_BINARY_DIR}/src/external/corefoundation/ppc-mirror")
	darling_ppc_library(CFNetwork
		SOURCES ${cfnetwork_ppc_sources}
		DEFINITIONS -DOBJC_OLD_DISPATCH_PROTOTYPES=1 -DINCLUDE_OBJC -DDEPLOYMENT_TARGET_MACOSX=1 -D__CONSTANT_CFSTRINGS__=1 -D__CONSTANT_STRINGS__=1
		INCLUDE_DIRECTORIES
			${CMAKE_CURRENT_SOURCE_DIR} ${CMAKE_CURRENT_SOURCE_DIR}/SharedCode ${CMAKE_CURRENT_SOURCE_DIR}/Proxies ${CMAKE_CURRENT_SOURCE_DIR}/HTTP
			${CMAKE_CURRENT_SOURCE_DIR}/Headers ${CMAKE_CURRENT_SOURCE_DIR}/Utils ${CMAKE_CURRENT_SOURCE_DIR}/../include
			${CMAKE_CURRENT_SOURCE_DIR}/../include/CFNetwork ${CMAKE_CURRENT_SOURCE_DIR}/../private_include ${CMAKE_CURRENT_SOURCE_DIR}/../private_include/CFNetwork
			"${ppc_cf_mirror}/corefoundation" "${ppc_cf_mirror}/corefoundation/include" "${ppc_cf_mirror}/foundation-include" "${ppc_cf_mirror}/foundation-include/Foundation"
			${CMAKE_SOURCE_DIR}/src/external/foundation/internal_include
		COMPILE_OPTIONS
			-fnext-runtime -fobjc-exceptions -fconstant-cfstrings
			-include "${ppc_cf_mirror}/corefoundation/macros.h" -include "${ppc_cf_mirror}/corefoundation/CoreFoundation_Prefix.h"
		OUTPUT_NAME CFNetwork
		INSTALL_NAME /System/Library/Frameworks/CFNetwork.framework/Versions/A/CFNetwork
		LIBRARIES system objc z CoreFoundation Foundation SystemConfiguration Security
		STATIC_LIBGCC)
	add_dependencies(CFNetwork_ppc cf_ppc_mirror foundation_include_ppc_mirror)
	# the ppc slice goes into the framework's fat file once the other slices have been joined
	darling_ppc_merge(CFNetwork CFNetwork)
endif ()
