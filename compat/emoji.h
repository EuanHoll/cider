#import <CoreText/CoreText.h>
CTFontRef SOWEmojiFont(CGFloat size);                                           // not retained; NULL: there is none
CFIndex SOWEmojiLength(const UniChar *text, CFIndex length, CFIndex at);        // in UTF-16 units; 0: no emoji there
