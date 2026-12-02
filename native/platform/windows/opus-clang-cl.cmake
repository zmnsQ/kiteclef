# The bundled Opus selects these source files at configure time and dispatches
# them at runtime. Enable SSE4.1 only for these translation units on x64.
function(kiteclef_opus_sse41)
    if(TARGET opus AND CMAKE_C_COMPILER_ID STREQUAL "Clang" AND OPUS_X86_MAY_HAVE_SSE4_1)
        set(simd_sources ${celt_sources_sse4_1} ${silk_sources_sse4_1} ${silk_sources_fixed_sse4_1})
        # The upstream lists also contain the baseline x86_silk_map.c dispatcher.
        list(FILTER simd_sources INCLUDE REGEX "_sse4_1[.]c$")
        set_property(SOURCE ${simd_sources} APPEND PROPERTY COMPILE_OPTIONS -msse4.1)
    endif()
endfunction()
cmake_language(DEFER CALL kiteclef_opus_sse41)
