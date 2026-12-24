// The parts of fixes.m: methods of Darling's that behave differently from Apple's. Other files of compat/ replace some
// of the same methods, and the order counts; so fixes.m puts all of these in place at once.
#pragma once
#import "sow.h"

void SOWInstallToolbarItems(void); // toolbaritems.m
void SOWInstallViews(void);        // views.m
void SOWInstallTextFields(void);   // textfields.m
void SOWInstallControllers(void);  // controllers.m
