# Keep serializers discoverable when a named companion is used.
-keepattributes InnerClasses,EnclosingMethod,Signature,*Annotation*
-keep,includedescriptorclasses class app.hermes.android.**$$serializer { *; }
