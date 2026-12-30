#pragma once // r126 (06-9): re-inclusion redeclared the cloud-save functions
#import <Foundation/Foundation.h>
#import "PeanutsMotor.h"
#import "ArranqueHost.h"
#import "PeanutsKits.h"

/// Partidas en la nube (engine/apple/front/CloudSaves.m): la
/// carpeta que el jugador elige en Partidas se guarda como
/// bookmark con alcance de seguridad y el front la pasa al
/// motor como DM_SAVE_SYNC al arrancar el juego
/// (dm_cloud_saves_env). Declaradas aquí porque CloudSaves.h
/// no está en el árbol parcial; las definiciones son las de
/// CloudSaves.m, sin envoltura nueva.
NSString *_Nullable dm_cloud_saves_path(BOOL *_Nullable stale); // r126 (06-4): nil is the no-folder answer
BOOL dm_store_cloud_saves(NSURL *_Nonnull url); // r126 (06-4)
void dm_clear_cloud_saves(void);
