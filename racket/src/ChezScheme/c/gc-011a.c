/* gc-011a.c
 * Copyright 1984-2017 Cisco Systems, Inc.
 * 
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 * 
 * http://www.apache.org/licenses/LICENSE-2.0
 * 
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

#include "system.h"

/* like "gc-011r.c", but while no live memory region has a limit: it
   keeps no remembered sets (see `NO_REMSETS` in "gc.c") */

#define GCENTRY S_gc_011a_entry
#define NO_REMSETS
#define MAX_CG 0
#define MIN_TG 1
#define MAX_TG 1
#define NO_NEWSPACE_MARKS
#include "gc.c"

void S_gc_011a(ptr tc) {
  (void)S_gc_011a_entry(tc, Sfalse);
}
