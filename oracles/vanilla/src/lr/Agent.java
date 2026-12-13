package lr;

import java.lang.classfile.*;
import java.lang.constant.ClassDesc;
import java.lang.constant.MethodTypeDesc;
import java.lang.instrument.ClassFileTransformer;
import java.lang.instrument.Instrumentation;
import java.security.ProtectionDomain;

/** Calls Trace.tick(level) as each ServerLevel.tick(BooleanSupplier) starts. */
public final class Agent {
    public static void premain(String arguments, Instrumentation instrumentation) {
        instrumentation.addTransformer(new ClassFileTransformer() {
            @Override
            public byte[] transform(ClassLoader loader, String name, Class<?> redefined, ProtectionDomain domain, byte[] bytes) {
                if (!"net/minecraft/server/level/ServerLevel".equals(name)) return null;
                try {
                    ClassFile files = ClassFile.of(ClassFile.ClassHierarchyResolverOption.of(ClassHierarchyResolver.ofResourceParsing(loader).orElse(ClassHierarchyResolver.defaultResolver())));
                    CodeTransform hook = new CodeTransform() {
                        @Override public void atStart(CodeBuilder builder) {
                            builder.aload(0);
                            builder.invokestatic(ClassDesc.of("lr.Trace"), "tick", MethodTypeDesc.ofDescriptor("(Ljava/lang/Object;)V"));
                        }
                        @Override public void accept(CodeBuilder builder, CodeElement element) { builder.with(element); }
                    };
                    return files.transformClass(files.parse(bytes), ClassTransform.transformingMethodBodies(
                        method -> method.methodName().equalsString("tick") && method.methodType().equalsString("(Ljava/util/function/BooleanSupplier;)V"), hook));
                } catch (Throwable failure) {
                    failure.printStackTrace();
                    return null;
                }
            }
        });
    }
}
