#ifndef CHAMOIS_RUNTIME_FACTORY_H
#define CHAMOIS_RUNTIME_FACTORY_H

#ifdef __cplusplus
extern "C" {
#endif

/// Creates a React Native JS runtime factory (a `facebook::react::JSRuntimeFactory`) whose runtimes
/// are Chamois runtimes. Return it from `createJSRuntimeFactory` of the React Native factory
/// delegate, in place of `jsrt_create_hermes_factory()`. React Native takes ownership.
void *jsrt_create_chamois_factory(void);

#ifdef __cplusplus
}
#endif

#endif // CHAMOIS_RUNTIME_FACTORY_H
