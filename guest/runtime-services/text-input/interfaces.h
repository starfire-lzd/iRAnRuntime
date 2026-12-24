// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#import <Foundation/Foundation.h>

@protocol RuntimeInputSystemService <NSObject>
- (instancetype)initWithMachName:(NSString *)name;
- (void)setDelegate:(id)delegate;
- (void)setEnabled:(BOOL)enabled;
- (void)_destroyListenerIfNecessary;
@end

@protocol RuntimeKeyboardOutput
- (void)insertText:(NSString *)text;
- (void)deleteBackward:(NSUInteger)count;
- (void)deleteForward:(NSUInteger)count;
- (void)setTextToCommit:(NSString *)text;
- (void)setUnmarkIfNecessary:(BOOL)value;
@end
@protocol RuntimeTextOperations
- (id<RuntimeKeyboardOutput>)keyboardOutput;
- (void)setSelectionRangeToAssert:(NSRange)range;
- (void)setStyledIntermediateText:(id)text;
- (void)setEditingActionSelector:(SEL)selector;
@end
@protocol RuntimeTextTraits <NSObject, NSCopying>
- (pid_t)processId;
- (NSString *)sceneID;
- (BOOL)isSingleLineDocument;
- (id)textInputTraits;
@end
@protocol RuntimeDocument <NSObject, NSCopying>
- (void)setTextCheckingAnnotatedString:(NSAttributedString *)value;
- (NSRange)selectedTextRange;
- (NSRange)markedTextRange;
- (id)documentState;
@end
@protocol RuntimeEditingSession <NSObject>
- (NSUUID *)uuid;
- (void)documentTraitsSafeAccess:(void (^)(id<RuntimeTextTraits> traits))body;
- (void)documentStateSafeAccess:(void (^)(id<RuntimeDocument> document))body;
- (void)modifyAndFlushTextOperations:(void (^)(id<RuntimeTextOperations>))edit
                      resultHandler:(void (^)(NSUInteger))reply;
@end
@interface NSObject (RuntimeTextPrivate)
- (BOOL)secureTextEntry;
- (NSInteger)keyboardType;
- (NSInteger)returnKeyType;
- (NSString *)string;
- (NSString *)markedText;
- (NSString *)contextBeforeInput;
- (NSString *)contextAfterInput;
- (NSRange)selectedRangeInMarkedText;
+ (id)intermediateTextWithInputString:(NSString *)input displayString:(NSAttributedString *)display
                  selectionLocation:(NSUInteger)location;
@end
