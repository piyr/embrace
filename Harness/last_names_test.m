// How the phone remote shortens the names of orchestras and singers: GetLastNames, in Utils.m.
//
//   clang -fobjc-arc -w -I Source -include Source/Prefix.pch -framework AppKit -framework AudioToolbox \
//     -o /tmp/last_names_test Harness/last_names_test.m Source/Utils.m && /tmp/last_names_test

#import <Foundation/Foundation.h>
#import "Utils.h"

// Utils.m wants it for something else.
const double TrackPlaybackRateStep = 0;

int main(void)
{
    @autoreleasepool {
        NSArray<NSArray<NSString *> *> *names = @[
            // Orchestras
            @[ @"Osvaldo Fresedo",        @"Fresedo" ],
            @[ @"Enrique Rodríguez",      @"Rodríguez" ],
            @[ @"Juan D'Arienzo",         @"D'Arienzo" ],
            @[ @"Juan D’Arienzo",         @"D’Arienzo" ],
            @[ @"Juan D' Arienzo",        @"D' Arienzo" ],
            @[ @"Ángel D'Agostino",       @"D'Agostino" ],
            @[ @"Carlos Di Sarli",        @"Di Sarli" ],
            @[ @"CARLOS DI SARLI",        @"DI SARLI" ],
            @[ @"C. Di Sarli",            @"Di Sarli" ],
            @[ @"Alfredo De Angelis",     @"De Angelis" ],
            @[ @"Julio De Caro",          @"De Caro" ],
            @[ @"Joaquín Do Reyes",       @"Do Reyes" ],
            @[ @"Eduardo Del Piano",      @"Del Piano" ],
            @[ @"Ernesto de la Cruz",     @"de la Cruz" ],
            @[ @"Juan de Dios Filiberto", @"Filiberto" ],
            @[ @"Juan Carlos Cobián",     @"Cobián" ],
            @[ @"Enrique Santos Discépolo", @"Discépolo" ],
            @[ @"Juan Sánchez Gorio",     @"Sánchez Gorio" ],
            @[ @"Osvaldo Fresedo Jr.",    @"Fresedo" ],
            @[ @"Juan Maglio \"Pacho\"",  @"Maglio" ],
            @[ @"Agesilao Ferrazzano",    @"Ferrazzano" ],
            @[ @"Eduardo Bianco-Bachicha", @"Bianco-Bachicha" ],

            // Singers
            @[ @"Raúl Berón",             @"Berón" ],
            @[ @"Enalmar De María",       @"De María" ],
            @[ @"Héctor de Rosas",        @"de Rosas" ],
            @[ @"Juan Carlos Miranda",    @"Miranda" ],
            @[ @"Ángel Vargas (voz)",     @"Ángel Vargas (voz)" ],
            @[ @"Charlo",                 @"Charlo" ],
            @[ @"Roberto \"Polaco\" Goyeneche",     @"Goyeneche" ],
            @[ @"Roberto Goyeneche \"El Polaco\"",  @"Goyeneche" ],
            @[ @"Antonio Rodríguez Lesende",        @"Rodríguez Lesende" ],
            @[ @"Leopoldo Díaz Vélez",              @"Díaz Vélez" ],
            @[ @"Juan B. Guido",                    @"Guido" ],

            // More than one, and what goes with a name
            @[ @"Roberto Rufino y Alberto Podestá",   @"Rufino y Podestá" ],
            @[ @"Roberto Rufino, Alberto Podestá",    @"Rufino, Podestá" ],
            @[ @"Carlos Dante & Julio Martel",        @"Dante & Martel" ],
            @[ @"Carlos Dante/Julio Martel",          @"Dante / Martel" ],
            @[ @"Carlos Dante, Julio Martel y Oscar Larroca", @"Dante, Martel y Larroca" ],
            @[ @"Juan D'Arienzo - Alberto Echagüe",   @"D'Arienzo - Echagüe" ],
            @[ @"Francisco Canaro con Roberto Maida", @"Canaro con Maida" ],
            @[ @"Juan D'Arienzo y su Orquesta Típica", @"D'Arienzo" ],
            @[ @"Francisco Canaro & His Orchestra",   @"Canaro" ],
            @[ @"Francisco Canaro y su Orquesta Típica con Ernesto Famá y Francisco Amor", @"Canaro con Famá y Amor" ],
            @[ @"Juan D'Arienzo;Alberto Echagüe",     @"D'Arienzo; Echagüe" ],
            @[ @"Francisco Fiorentino y Coro",        @"Fiorentino y Coro" ],

            // Not the one meant by the last name alone
            @[ @"Rafael Canaro",                      @"Rafael Canaro" ],
            @[ @"Roberto Caló",                       @"Roberto Caló" ],
            @[ @"Leopoldo Federico",                  @"Leopoldo Federico" ],
            @[ @"Antonio Maida",                      @"Antonio Maida" ],
            @[ @"Elba Berón",                         @"Elba Berón" ],
            @[ @"Roberto Firpo (Cuarteto)",           @"Roberto Firpo (Cuarteto)" ],
            @[ @"Roberto Firpo hijo",                 @"Roberto Firpo hijo" ],
            @[ @"Roberto Firpo y su Cuarteto",        @"Firpo y su Cuarteto" ],
            @[ @"Francisco Canaro y su Quinteto Pirincho", @"Canaro y su Quinteto Pirincho" ],
            @[ @"José García y sus Zorros Grises",    @"García y sus Zorros Grises" ],

            // Two in one, or no telling
            @[ @"Ángel D'Agostino-Ángel Vargas",      @"Ángel D'Agostino-Ángel Vargas" ],
            @[ @"Carlos Di Sarli (Roberto Rufino)",   @"Carlos Di Sarli (Roberto Rufino)" ],
            @[ @"Carlos Di Sarli Roberto Rufino",     @"Carlos Di Sarli Roberto Rufino" ],
            @[ @"Juan D'Arienzo 1937",                @"Juan D'Arienzo 1937" ],
            @[ @"Miranda, Juan Carlos",               @"Miranda, Juan Carlos" ],
            @[ @"O. T. Víctor",                       @"O. T. Víctor" ],

            // Nothing but a last name to begin with
            @[ @"Fresedo",         @"Fresedo" ],
            @[ @"Di Sarli",        @"Di Sarli" ],
            @[ @"De Angelis",      @"De Angelis" ],
            @[ @"D'Arienzo, Juan", @"D'Arienzo, Juan" ],

            // No person's name
            @[ @"Instrumental",               @"Instrumental" ],
            @[ @"Orquesta Típica Víctor",     @"Orquesta Típica Víctor" ],
            @[ @"Víctor Popular",             @"Víctor Popular" ],
            @[ @"Orquesta Típica Los Provincianos", @"Orquesta Típica Los Provincianos" ],
            @[ @"Quinteto Don Pancho",        @"Quinteto Don Pancho" ],
            @[ @"Quinteto Pirincho",          @"Quinteto Pirincho" ],
            @[ @"Francisco Canaro (Quinteto Pirincho)", @"Francisco Canaro (Quinteto Pirincho)" ],
            @[ @"Sexteto Mayor",              @"Sexteto Mayor" ],
            @[ @"Trío Ciriaco Ortiz",         @"Trío Ciriaco Ortiz" ],
            @[ @"Color Tango",                @"Color Tango" ],
            @[ @"Los Reyes del Tango",        @"Los Reyes del Tango" ],
            @[ @"La Juan D'Arienzo",          @"La Juan D'Arienzo" ],
            @[ @"La 2x4",                     @"La 2x4" ],
            @[ @"Solo Tango Orquesta",        @"Solo Tango Orquesta" ],
            @[ @"Hyperion Ensemble",          @"Hyperion Ensemble" ],
            @[ @"Gotan Project",              @"Gotan Project" ],
            @[ @"Otros Aires",                @"Otros Aires" ],
            @[ @"Fervor de Buenos Aires",     @"Fervor de Buenos Aires" ],
            @[ @"Café de los Maestros",       @"Café de los Maestros" ],
            @[ @"Quadro Nuevo",               @"Quadro Nuevo" ],
            @[ @"Príncipe Azul",              @"Príncipe Azul" ],
            @[ @"Various Artists",            @"Various Artists" ],
            @[ @"",                           @"" ],
            @[ @"   ",                        @"   " ],
            @[ @"y su Orquesta",              @"y su Orquesta" ],
            @[ @"&",                          @"&" ],
            @[ @"\"\"",                       @"\"\"" ],
            @[ @"( )",                        @"( )" ],
        ];

        int failures = 0;

        for (NSArray<NSString *> *pair in names) {
            NSString *result = GetLastNames(pair[0]);

            if (![result isEqualToString:pair[1]]) {
                failures++;
                printf("  FAIL  \"%s\" is \"%s\", not \"%s\"\n", [pair[0] UTF8String], [pair[1] UTF8String], [result UTF8String]);
            }
        }

        if (GetLastNames(nil)) { failures++; printf("  FAIL  no name is no last name\n"); }

        // Read for each track once a second while a phone is looking.
        NSDate *start = [NSDate date];
        for (int i = 0; i < 200; i++) for (NSArray<NSString *> *pair in names) @autoreleasepool { GetLastNames(pair[0]); }

        printf("%ld names, %d wrong, %.1f microseconds each\n", (long)[names count], failures, -[start timeIntervalSinceNow] * 1e6 / (200.0 * [names count]));

        return failures ? 1 : 0;
    }
}
