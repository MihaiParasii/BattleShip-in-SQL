USE master
GO

DROP DATABASE IF EXISTS BattleShip
GO

CREATE DATABASE BattleShip
GO

ALTER DATABASE BattleShip
    SET ENABLE_BROKER WITH ROLLBACK IMMEDIATE;
GO

USE BattleShip;
GO

CREATE MESSAGE TYPE [//BattleShip/TurnNotification]
    VALIDATION = NONE;
GO

CREATE CONTRACT [//BattleShip/TurnContract]
    ([//BattleShip/TurnNotification] SENT BY INITIATOR);
GO

CREATE QUEUE TurnNotificationQueue;
GO

CREATE SERVICE [//BattleShip/TurnService]
    ON QUEUE TurnNotificationQueue
    ([//BattleShip/TurnContract]);
GO

CREATE TABLE UserDialogs
(
    UserLogin    NVARCHAR(50) PRIMARY KEY,
    DialogHandle UNIQUEIDENTIFIER NOT NULL,
    CreatedAt    DATETIME2 DEFAULT GETDATE()
);
GO

CREATE TABLE Board
(
    Id        UNIQUEIDENTIFIER NOT NULL PRIMARY KEY,
    UserLogin NVARCHAR(50)     NOT NULL
)
GO

CREATE TABLE Game
(
    Id               UNIQUEIDENTIFIER NOT NULL PRIMARY KEY,
    User1Board       UNIQUEIDENTIFIER REFERENCES Board,
    User2Board       UNIQUEIDENTIFIER REFERENCES Board,
    IsFinished       BIT              NOT NULL,
    Winner           NVARCHAR(50),
    CurrentTurn      NVARCHAR(50),
    User1Login       NVARCHAR(50),
    User2Login       VARCHAR(50),
    GameSettingsId   UNIQUEIDENTIFIER NOT NULL,
    CreatedAt        DATETIME2    DEFAULT GETDATE(),
    GameName         NVARCHAR(100),
    IsPrivate        BIT          DEFAULT 0,
    GameStatus       NVARCHAR(20) DEFAULT 'WaitingForPlayer'
        CHECK ([GameStatus] = 'Finished' OR [GameStatus] = 'InProgress' OR [GameStatus] = 'WaitingForPlayer'),
    GamePasswordSalt VARBINARY(16),
    GamePassword     VARBINARY(64)
)
GO

CREATE TABLE Ship
(
    Id                   UNIQUEIDENTIFIER NOT NULL PRIMARY KEY,
    IsFullDestroyed      BIT              NOT NULL,
    IsPartiallyDestroyed BIT              NOT NULL,
    BoardId              UNIQUEIDENTIFIER NOT NULL,
    UserLogin            NVARCHAR(50)     NOT NULL,
    Length               INT              NOT NULL
)
GO

CREATE TABLE ShipEntry
(
    Id        UNIQUEIDENTIFIER NOT NULL PRIMARY KEY,
    ShipId    UNIQUEIDENTIFIER NOT NULL REFERENCES Ship,
    Row       INT              NOT NULL,
    Col       CHAR             NOT NULL,
    IsHit     BIT              NOT NULL,
    UserLogin NVARCHAR(50)     NOT NULL
)
GO

CREATE TABLE ShipLengthSettingsGroup
(
    Id         UNIQUEIDENTIFIER NOT NULL PRIMARY KEY,
    ShipsCount INT              NOT NULL CHECK ([ShipsCount] > 0)
)
GO

INSERT INTO ShipLengthSettingsGroup (Id, ShipsCount)
VALUES (NEWID(), 10)

CREATE TABLE ShipLengthSettings
(
    GroupId    UNIQUEIDENTIFIER NOT NULL REFERENCES ShipLengthSettingsGroup,
    ShipLength INT              NOT NULL,
    MaxCount   INT              NOT NULL,
    PRIMARY KEY (GroupId, ShipLength)
)
GO

CREATE TABLE GameSettings
(
    Id                   UNIQUEIDENTIFIER NOT NULL PRIMARY KEY,
    ShipLengthSettingsId UNIQUEIDENTIFIER NOT NULL REFERENCES ShipLengthSettingsGroup,
    BoardSize            SMALLINT         NOT NULL
)
GO

INSERT INTO ShipLengthSettings (GroupId, ShipLength, MaxCount)
VALUES ((SELECT id FROM ShipLengthSettingsGroup), 1, 4),
       ((SELECT id FROM ShipLengthSettingsGroup), 2, 3),
       ((SELECT id FROM ShipLengthSettingsGroup), 3, 2),
       ((SELECT id FROM ShipLengthSettingsGroup), 4, 1)
GO

CREATE TABLE Shot
(
    Id              UNIQUEIDENTIFIER NOT NULL PRIMARY KEY,
    AttackerLogin   NVARCHAR(50)     NOT NULL,
    DefenderBoardId UNIQUEIDENTIFIER NOT NULL REFERENCES Board,
    Row             INT              NOT NULL,
    Col             CHAR             NOT NULL,
    IsHit           BIT              NOT NULL
)
GO

CREATE TABLE Symbols
(
    Entity NVARCHAR(100) NOT NULL,
    Scope  NVARCHAR(50)  NOT NULL,
    Symbol NCHAR         NOT NULL,
    PRIMARY KEY (Entity, Scope)
)
GO

INSERT INTO Symbols
VALUES ('Ship', 'Global', N'#'),
       ('Miss', 'Global', N'o'),
       ('Hit', 'Global', N'X'),
       ('Empty', 'Global', N'·');
GO

CREATE OR ALTER PROCEDURE dbo.GenerateSalt @Salt VARBINARY(16) OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET @Salt = CRYPT_GEN_RANDOM(16);
END
GO

-- Hash password with salt using SHA2_512
CREATE OR ALTER FUNCTION dbo.HashPassword(
    @Password NVARCHAR(100),
    @Salt VARBINARY(16)
)
    RETURNS VARBINARY(64)
AS
BEGIN
    RETURN HASHBYTES('SHA2_512', CAST(@Password AS VARBINARY(200)) + @Salt);
END
GO

CREATE OR ALTER FUNCTION dbo.VerifyPassword(
    @Password NVARCHAR(100),
    @StoredHash VARBINARY(64),
    @Salt VARBINARY(16)
)
    RETURNS BIT
AS
BEGIN
    DECLARE @ComputedHash VARBINARY(64) = dbo.HashPassword(@Password, @Salt);

    IF @ComputedHash = @StoredHash
        RETURN 1;

    RETURN 0;
END
GO

CREATE OR ALTER PROCEDURE SetShip @Row INT,
                                  @Col CHAR(1),
                                  @Length INT,
                                  @Orientation CHAR(1)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    BEGIN TRY
        BEGIN TRAN;
        SET @Col = UPPER(@Col)

        DECLARE @userLogin NVARCHAR(50) = USER_NAME();
        DECLARE @boardId UNIQUEIDENTIFIER;

        SELECT TOP 1 @boardId = CASE
                                    WHEN User1Login = @UserLogin THEN User1Board
                                    WHEN User2Login = @UserLogin THEN User2Board END
        FROM Game
        WHERE (User1Login = @UserLogin OR User2Login = @UserLogin)
          AND IsFinished = 0;

        EXEC ValidateShip @BoardId, @Row, @Col, @Length, @Orientation;

        DECLARE @ShipId UNIQUEIDENTIFIER = NEWID();
        DECLARE @RemainedToSetShips TABLE
                                    (
                                        Length INT,
                                        Count  INT
                                    );

        INSERT INTO Ship(Id, IsFullDestroyed, IsPartiallyDestroyed, BoardId, UserLogin, Length)
        VALUES (@ShipId, 0, 0, @BoardId, @userLogin, @Length);

        DECLARE @i INT = 0;
        WHILE @i < @Length
            BEGIN
                DECLARE @targetRow INT = @Row;
                DECLARE @targetCol CHAR(1) = @Col;

                IF @Orientation = 'V'
                    SET @targetRow = @Row + @i;
                ELSE
                    SET @targetCol = CHAR(ASCII(@Col) + @i);

                INSERT INTO ShipEntry(Id, ShipId, Row, Col, IsHit, UserLogin)
                VALUES (NEWID(), @ShipId, @targetRow, @targetCol, 0, @userLogin);

                SET @i += 1;
            END
        COMMIT TRAN;


        INSERT INTO @RemainedToSetShips (Length, Count)
        SELECT sls.ShipLength,
               sls.MaxCount - ISNULL(COUNT(s.Id), 0) AS RemainingCount
        FROM Game g
                 INNER JOIN GameSettings gs ON gs.Id = g.GameSettingsId
                 INNER JOIN ShipLengthSettingsGroup slsg ON slsg.Id = gs.ShipLengthSettingsId
                 INNER JOIN ShipLengthSettings sls ON sls.GroupId = slsg.Id
                 LEFT JOIN Board b ON b.Id = @BoardId
                 LEFT JOIN Ship s ON s.BoardId = b.Id AND s.Length = sls.ShipLength
        WHERE (g.User1Board = @BoardId OR g.User2Board = @BoardId)
        GROUP BY sls.ShipLength, sls.MaxCount
        HAVING sls.MaxCount - ISNULL(COUNT(s.Id), 0) > 0;

        EXEC PrintMyBoard;

        PRINT '';
        PRINT 'Ship set successfully.';

        IF (SELECT COUNT(*) FROM @RemainedToSetShips) = 0
            PRINT 'You have no more ships to set.';
        ELSE
            BEGIN
                DECLARE @Message NVARCHAR(200);
                DECLARE ship_cursor CURSOR FOR
                    SELECT 'You should set '
                               + CAST(r.Count AS NVARCHAR(10))
                               + ' ships with length '
                               + CAST(r.Length AS NVARCHAR(10))
                               + '.'
                    FROM @RemainedToSetShips AS r
                    WHERE r.Count != 0;

                OPEN ship_cursor;
                FETCH NEXT FROM ship_cursor INTO @Message;

                WHILE @@FETCH_STATUS = 0
                    BEGIN
                        PRINT @Message;
                        FETCH NEXT FROM ship_cursor INTO @Message;
                    END

                CLOSE ship_cursor;
                DEALLOCATE ship_cursor;
            END

    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRAN;

        DECLARE @ErrMsg NVARCHAR(4000) = ERROR_MESSAGE();

        PRINT @ErrMsg;
    END CATCH
END
GO

CREATE OR ALTER PROCEDURE ValidateShip @BoardId UNIQUEIDENTIFIER,
                                       @Row INT,
                                       @Col CHAR(1),
                                       @Length INT,
                                       @Orientation CHAR(1)
AS
BEGIN
    SET NOCOUNT ON;

    SET @Col = UPPER(@Col);
    SET @Orientation = UPPER(@Orientation);

    DECLARE @boardLength SMALLINT;
    DECLARE @CurrentCount INT;
    DECLARE @MaxAllowed INT;

    SELECT @boardLength = gs.BoardSize,
           @CurrentCount = (SELECT COUNT(*) FROM Ship WHERE BoardId = @BoardId AND Length = @Length),
           @MaxAllowed = sls.MaxCount
    FROM Game AS g
             INNER JOIN GameSettings AS gs ON gs.Id = g.GameSettingsId
             INNER JOIN ShipLengthSettingsGroup slsg ON slsg.Id = gs.ShipLengthSettingsId
             INNER JOIN ShipLengthSettings sls ON sls.GroupId = slsg.Id AND sls.ShipLength = @Length
    WHERE (g.User1Board = @BoardId OR g.User2Board = @BoardId);

    IF @MaxAllowed IS NULL
        RAISERROR ('You cannot place ship of this length.',16,1);

    IF ASCII(@Col) < ASCII('A') OR ASCII(@Col) >= ASCII('A') + @boardLength
        RAISERROR ('Invalid column.',16,1);

    IF @Row < 1 OR @Row > @boardLength
        RAISERROR ('Invalid row.',16,1);

    IF @Orientation NOT IN ('H', 'V')
        RAISERROR ('Invalid orientation.',16,1);

    IF (@Orientation = 'H' AND ASCII(@Col) + @Length - 1 > (ASCII('A') + @boardLength - 1))
        RAISERROR ('Ship exceeds board horizontally.',16,1);

    IF (@Orientation = 'V' AND @Row + @Length - 1 > @boardLength)
        RAISERROR ('Ship exceeds board vertically.',16,1);

    IF @CurrentCount >= @MaxAllowed
        RAISERROR ('Cannot place more ships of this length.',16,1);

    DECLARE @i INT = 0;
    WHILE @i < @Length
        BEGIN
            DECLARE @targetRow INT = @Row;
            DECLARE @targetCol CHAR(1) = @Col;

            IF @Orientation = 'V'
                SET @targetRow = @Row + @i;
            ELSE
                SET @targetCol = CHAR(ASCII(@Col) + @i);

            IF EXISTS (SELECT 1
                       FROM ShipEntry se
                                INNER JOIN Ship s ON s.Id = se.ShipId
                       WHERE s.BoardId = @BoardId
                         AND se.Row BETWEEN @targetRow - 1 AND @targetRow + 1
                         AND ASCII(se.Col) BETWEEN ASCII(@targetCol) - 1 AND ASCII(@targetCol) + 1)
                RAISERROR ('Ship overlaps or touches another ship.',16,1);

            SET @i += 1;
        END
END
GO

CREATE OR ALTER PROCEDURE TakeShot @Row INT,
                                   @Col CHAR(1)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @UserLogin NVARCHAR(50) = USER_NAME();
    DECLARE @GameId UNIQUEIDENTIFIER,
        @OpponentLogin NVARCHAR(50),
        @OpponentBoard UNIQUEIDENTIFIER,
        @UserBoard UNIQUEIDENTIFIER,
        @CurrentTurn NVARCHAR(50);

    BEGIN TRY
        BEGIN TRAN;

        SELECT TOP 1 @GameId = g.Id,
                     @OpponentLogin = IIF(g.User1Login = @UserLogin, g.User2Login, g.User1Login),
                     @OpponentBoard = IIF(g.User1Login = @UserLogin, g.User2Board, g.User1Board),
                     @UserBoard = IIF(g.User1Login = @UserLogin, g.User1Board, g.User2Board),
                     @CurrentTurn = g.CurrentTurn,
                     @col = UPPER(@Col)
        FROM Game g
        WHERE (g.User1Login = @UserLogin OR g.User2Login = @UserLogin)
          AND g.IsFinished = 0;

        EXEC ValidateTakeShot @GameId, @UserLogin, @CurrentTurn, @OpponentBoard, @Row, @Col;

        DECLARE @ShipEntryId UNIQUEIDENTIFIER =
            (SELECT TOP 1 se.Id
             FROM ShipEntry se
                      INNER JOIN Ship s ON s.Id = se.ShipId
             WHERE s.BoardId = @OpponentBoard
               AND se.Row = @Row
               AND se.Col = @Col);

        DECLARE @Result NVARCHAR(100);
        DECLARE @ShipId UNIQUEIDENTIFIER;
        DECLARE @IsDestroyed BIT = 0;

        IF @ShipEntryId IS NULL
            BEGIN
                INSERT INTO Shot(Id, DefenderBoardId, Row, Col, IsHit, AttackerLogin)
                VALUES (NEWID(), @OpponentBoard, @Row, @Col, 0, @UserLogin);

                SET @Result = 'Miss';
            END
        ELSE
            BEGIN
                UPDATE ShipEntry SET IsHit = 1 WHERE Id = @ShipEntryId;

                SET @ShipId = (SELECT ShipId FROM ShipEntry WHERE Id = @ShipEntryId);

                INSERT INTO Shot(Id, DefenderBoardId, Row, Col, IsHit, AttackerLogin)
                VALUES (NEWID(), @OpponentBoard, @Row, @Col, 1, @UserLogin);

                IF NOT EXISTS (SELECT 1 FROM ShipEntry WHERE ShipId = @ShipId AND IsHit = 0)
                    BEGIN
                        SET @IsDestroyed = 1;
                        UPDATE Ship SET IsFullDestroyed = 1, IsPartiallyDestroyed = 0 WHERE Id = @ShipId;
                        SET @Result = 'Ship destroyed!';
                    END
                ELSE
                    BEGIN
                        UPDATE Ship SET IsPartiallyDestroyed = 1 WHERE Id = @ShipId; SET @Result = 'Hit!';
                    END
            END

        IF NOT EXISTS (SELECT 1
                       FROM Ship s
                       WHERE s.BoardId = @OpponentBoard
                         AND s.IsFullDestroyed = 0)
            BEGIN
                UPDATE Game
                SET IsFinished  = 1,
                    Winner      = @UserLogin,
                    CurrentTurn = NULL
                WHERE Id = @GameId;

                SET @Result = 'All opponent ships destroyed! You win!';
                COMMIT TRAN;
                PRINT '';
                PRINT '====================================';
                PRINT @Result;
                PRINT '====================================';
                PRINT '';

                EXEC NotifyPlayerTurn @OpponentLogin, 'Game ended. You lost.';
            END
        ELSE
            BEGIN
                IF @Result = 'Miss'
                    BEGIN
                        UPDATE Game SET CurrentTurn = @OpponentLogin WHERE Id = @GameId;

                        COMMIT TRAN;

                        PRINT '';
                        PRINT @Result + ' - Turn passes to opponent.';
                        EXEC PrintBothBoards;
                        EXEC NotifyPlayerTurn @OpponentLogin, 'Your turn!';
                        EXEC WaitForTurn;
                    END
                ELSE
                    BEGIN
                        UPDATE Game SET CurrentTurn = @UserLogin WHERE Id = @GameId;

                        COMMIT TRAN;

                        PRINT '';
                        PRINT @Result + ' - You get another turn!';
                        EXEC PrintBothBoards;
                    END
            END

    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRAN;

        DECLARE @ErrMsg NVARCHAR(4000) = ERROR_MESSAGE();
        PRINT @ErrMsg;
    END CATCH
END
GO

CREATE OR ALTER PROCEDURE ValidateTakeShot @GameId UNIQUEIDENTIFIER,
                                           @UserLogin NVARCHAR(50),
                                           @CurrentTurn NVARCHAR(50),
                                           @OpponentBoard UNIQUEIDENTIFIER,
                                           @Row INT,
                                           @Col CHAR(1)
AS
BEGIN
    SET NOCOUNT ON;

    IF @GameId IS NULL
        RAISERROR ('No active game found for current user. Create or join a game first.', 16, 1);

    DECLARE @GameStatus NVARCHAR(20) = (SELECT GameStatus FROM Game WHERE Id = @GameId);

    IF @GameStatus = 'WaitingForPlayer'
        RAISERROR ('Game has not started yet. Waiting for another player to join.', 16, 1);

    DECLARE @User1ShipsReady BIT, @User2ShipsReady BIT;

    WITH RequiredShips AS (SELECT g.User1Board,
                                  g.User2Board,
                                  sls.ShipLength,
                                  sls.MaxCount
                           FROM Game g
                                    INNER JOIN GameSettings gs ON g.GameSettingsId = gs.Id
                                    INNER JOIN ShipLengthSettingsGroup slsg ON slsg.Id = gs.ShipLengthSettingsId
                                    INNER JOIN ShipLengthSettings sls ON sls.GroupId = slsg.Id
                           WHERE g.Id = @GameId),
         ActualShips AS (SELECT rs.User1Board,
                                rs.User2Board,
                                rs.ShipLength,
                                rs.MaxCount,
                                COUNT(CASE WHEN s.BoardId = rs.User1Board THEN 1 END) AS User1ShipCount,
                                COUNT(CASE WHEN s.BoardId = rs.User2Board THEN 1 END) AS User2ShipCount
                         FROM RequiredShips rs
                                  LEFT JOIN Ship s ON s.Length = rs.ShipLength
                             AND (s.BoardId = rs.User1Board OR s.BoardId = rs.User2Board)
                         GROUP BY rs.User1Board, rs.User2Board, rs.ShipLength, rs.MaxCount)

    SELECT @User1ShipsReady = IIF(EXISTS (SELECT 1 FROM ActualShips WHERE User1ShipCount != MaxCount), 0, 1),
           @User2ShipsReady = IIF(EXISTS (SELECT 1 FROM ActualShips WHERE User2ShipCount != MaxCount), 0, 1);

    IF @User1ShipsReady = 0 OR @User2ShipsReady = 0
        THROW 50000, 'Cannot start shooting. All ships must be set by both players first.', 1;

    IF @CurrentTurn IS NOT NULL AND @CurrentTurn <> @UserLogin
        THROW 50000,'Not your turn!', 1;

    DECLARE @BoardSize INT = (SELECT gs.BoardSize
                              FROM GameSettings AS gs
                                       INNER JOIN Game AS g ON gs.Id = g.GameSettingsId
                              WHERE g.Id = @GameId);

    IF ASCII(@Col) < ASCII('A') OR ASCII(@Col) >= ASCII('A') + @BoardSize
        THROW 50000, N'Invalid column.', 1;

    IF @Row NOT BETWEEN 1 AND @BoardSize
        THROW 50000, N'Invalid row.',1;

    IF EXISTS (SELECT 1
               FROM Shot
               WHERE DefenderBoardId = @OpponentBoard
                 AND [Row] = @Row
                 AND [Col] = @Col)
        THROW 50000, 'This cell was already shot.', 1;
END
GO

CREATE OR ALTER PROCEDURE PrintBothBoards
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @userLogin NVARCHAR(50) = USER_NAME();

    DECLARE @myBoardId UNIQUEIDENTIFIER;
    DECLARE @opponentBoardId UNIQUEIDENTIFIER;

    SELECT TOP 1 @myBoardId = CASE
                                  WHEN g.User1Login = @UserLogin THEN g.User1Board
                                  WHEN g.User2Login = @UserLogin THEN g.User2Board END,
                 @opponentBoardId = CASE
                                        WHEN g.User1Login = @UserLogin THEN g.User2Board
                                        WHEN g.User2Login = @UserLogin THEN g.User1Board END
    FROM Game g
    WHERE (g.User1Login = @UserLogin OR g.User2Login = @UserLogin)
      AND g.IsFinished = 0;

    DECLARE @boardLength SMALLINT = (SELECT gs.BoardSize
                                     FROM GameSettings gs
                                              INNER JOIN Game g ON gs.Id = g.GameSettingsId
                                     WHERE g.User1Board = @myBoardId
                                        OR g.User2Board = @myBoardId);

    DECLARE @MissSymbol NCHAR(1) = COALESCE(
            (SELECT Symbol FROM Symbols WHERE Entity = 'Miss' AND Scope = USER_NAME()),
            (SELECT Symbol FROM Symbols WHERE Entity = 'Miss' AND Scope = 'Global'));

    DECLARE @HitSymbol NCHAR(1) = COALESCE(
            (SELECT Symbol FROM Symbols WHERE Entity = 'Hit' AND Scope = USER_NAME()),
            (SELECT Symbol FROM Symbols WHERE Entity = 'Hit' AND Scope = 'Global'));

    DECLARE @EmptySymbol NCHAR(1) = COALESCE(
            (SELECT Symbol FROM Symbols WHERE Entity = 'Empty' AND Scope = USER_NAME()),
            (SELECT Symbol FROM Symbols WHERE Entity = 'Empty' AND Scope = 'Global'));

    DECLARE @ShipSymbol NCHAR(1) = COALESCE(
            (SELECT Symbol FROM Symbols WHERE Entity = 'Ship' AND Scope = USER_NAME()),
            (SELECT Symbol FROM Symbols WHERE Entity = 'Ship' AND Scope = 'Global'));


    DECLARE @Row INT = 1;
    DECLARE @Col CHAR(1);
    DECLARE @MyCell NCHAR(1);
    DECLARE @OpCell NCHAR(1);
    DECLARE @IsHit BIT;

    DECLARE @boardWidth INT = @boardLength * 3 + 4; -- Each column is 3 chars wide, plus initial '. ' and row number
    DECLARE @headerPadding INT = (@boardWidth - LEN(@userLogin) - 2) / 2; -- -2 for parentheses
    DECLARE @extendedUserLogin NVARCHAR(100) = REPLICATE(' ', @headerPadding) + '(' + @userLogin + ')' +
                                               REPLICATE(' ', @headerPadding);

    DECLARE @colHeaders NVARCHAR(200) = '.  ';
    DECLARE @i INT = 0;
    WHILE @i < @boardLength
        BEGIN
            SET @colHeaders += ' ' + CHAR(ASCII('A') + @i) + ' ';
            SET @i += 1;
        END

    PRINT 'My Board' + @extendedUserLogin + 'Opponent Board';
    PRINT @colHeaders + '       ' + @colHeaders;

    WHILE @Row <= @boardLength
        BEGIN
            DECLARE @MyRowText NVARCHAR(50) = CAST(@Row AS CHAR(2)) + ' ';
            DECLARE @OpRowText NVARCHAR(50) = CAST(@Row AS CHAR(2)) + ' ';

            SET @Col = 'A';
            WHILE ASCII(@Col) < ASCII('A') + @boardLength
                BEGIN
                    SELECT TOP 1 @IsHit = s.IsHit
                    FROM Shot s
                    WHERE s.DefenderBoardId = @myBoardId
                      AND s.Row = @Row
                      AND s.Col = @Col;

                    IF @MyCell IS NULL
                        SET @MyCell = @EmptySymbol;

                    SELECT TOP 1 @MyCell = @ShipSymbol
                    FROM ShipEntry se
                             INNER JOIN Ship s ON se.ShipId = s.Id
                    WHERE s.BoardId = @myBoardId
                      AND se.Row = @Row
                      AND se.Col = @Col;

                    IF @IsHit = 1 AND @MyCell = @ShipSymbol
                        SET @MyCell = @HitSymbol;
                    ELSE
                        IF @IsHit = 0
                            SET @MyCell = @MissSymbol;

                    SET @MyRowText += ' ' + @MyCell + ' ';

                    SET @Col = CHAR(ASCII(@Col) + 1);
                    SET @MyCell = NULL;
                    SET @IsHit = NULL;
                END

            SET @Col = 'A';
            WHILE ASCII(@Col) < ASCII('A') + @boardLength
                BEGIN
                    SELECT TOP 1 @IsHit = s.IsHit
                    FROM Shot s
                    WHERE s.DefenderBoardId = @opponentBoardId
                      AND s.Row = @Row
                      AND s.Col = @Col;

                    IF @IsHit IS NULL
                        SET @OpCell = @EmptySymbol;
                    ELSE
                        IF @IsHit = 1
                            SET @OpCell = @HitSymbol;
                        ELSE
                            SET @OpCell = @MissSymbol;

                    SET @OpRowText += ' ' + @OpCell + ' ';

                    SET @Col = CHAR(ASCII(@Col) + 1);
                    SET @IsHit = NULL;
                    SET @OpCell = NULL;
                END

            PRINT @MyRowText + '       ' + @OpRowText;

            SET @Row += 1;
        END
END
GO

CREATE OR ALTER PROCEDURE PrintMyBoard
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @userLogin NVARCHAR(50) = USER_NAME();
    DECLARE @boardId UNIQUEIDENTIFIER;

    SELECT TOP 1 @boardId = CASE
                                WHEN User1Login = @UserLogin THEN User1Board
                                WHEN User2Login = @UserLogin THEN User2Board END
    FROM Game
    WHERE (User1Login = @UserLogin OR User2Login = @UserLogin)
      AND IsFinished = 0;

    DECLARE @boardLength SMALLINT = (SELECT gs.BoardSize
                                     FROM GameSettings gs
                                              INNER JOIN Game g ON gs.Id = g.GameSettingsId
                                     WHERE g.User1Board = @boardId
                                        OR g.User2Board = @boardId);

    DECLARE @EmptySymbol NCHAR(1) = COALESCE(
            (SELECT Symbol FROM Symbols WHERE Entity = 'Empty' AND Scope = USER_NAME()),
            (SELECT Symbol FROM Symbols WHERE Entity = 'Empty' AND Scope = 'Global'));

    DECLARE @ShipSymbol NCHAR(1) = COALESCE(
            (SELECT Symbol FROM Symbols WHERE Entity = 'Ship' AND Scope = USER_NAME()),
            (SELECT Symbol FROM Symbols WHERE Entity = 'Ship' AND Scope = 'Global'));

    DECLARE @Row INT;
    DECLARE @Col CHAR(1);
    DECLARE @CellValue NCHAR(1);

    DECLARE @colHeaders NVARCHAR(200) = '.  ';
    DECLARE @i INT = 0;
    WHILE @i < @boardLength
        BEGIN
            SET @colHeaders += ' ' + CHAR(ASCII('A') + @i) + ' ';
            SET @i += 1;
        END


    PRINT 'Board ' + CAST(@userLogin AS NVARCHAR(50));
    PRINT @colHeaders;

    SET @Row = 1;
    WHILE @Row <= @boardLength
        BEGIN
            DECLARE @RowText NVARCHAR(200) = CAST(@Row AS CHAR(2)) + ' ';

            SET @Col = 'A';
            WHILE ASCII(@Col) < ASCII('A') + @boardLength
                BEGIN
                    SELECT TOP 1 @CellValue = @ShipSymbol
                    FROM ShipEntry se
                             INNER JOIN Ship s ON se.ShipId = s.Id
                    WHERE s.BoardId = @BoardId
                      AND se.Row = @Row
                      AND se.Col = @Col;

                    IF @CellValue IS NULL
                        SET @CellValue = @EmptySymbol;

                    SET @RowText = @RowText + ' ' + @CellValue + ' ';

                    SET @Col = CHAR(ASCII(@Col) + 1);
                    SET @CellValue = NULL;
                END

            PRINT @RowText;
            SET @Row = @Row + 1;
        END
END
GO

CREATE OR ALTER PROCEDURE ChangeSymbolByEntity @Entity NVARCHAR(20),
                                               @Symbol NCHAR(1)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    BEGIN TRY
        BEGIN TRAN;

        DECLARE @UserLogin NVARCHAR(50) = USER_NAME();

        IF EXISTS (SELECT 1 FROM Symbols WHERE Entity = @Entity AND Scope = @UserLogin)
            UPDATE Symbols SET Symbol = @Symbol WHERE Entity = @Entity AND Scope = @UserLogin;
        ELSE
            INSERT INTO Symbols (Entity, Symbol, Scope) VALUES (@Entity, @Symbol, @UserLogin);

        COMMIT TRAN;

        PRINT @Entity + ' symbol changed to ''' + @Symbol + ''' successfully.';
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRAN;

        DECLARE @ErrMsg NVARCHAR(4000) = ERROR_MESSAGE();
        RAISERROR (@ErrMsg, 16, 1);
    END CATCH
END
GO

CREATE OR ALTER PROCEDURE ChangeShipSymbol @Symbol NCHAR(1)
AS
    EXEC ChangeSymbolByEntity @Entity = N'Ship', @Symbol = @Symbol;
GO

CREATE OR ALTER PROCEDURE ChangeEmptySymbol @Symbol NCHAR(1)
AS
    EXEC ChangeSymbolByEntity @Entity = N'Empty', @Symbol = @Symbol;
GO

CREATE OR ALTER PROCEDURE ChangeHitSymbol @Symbol NCHAR(1)
AS
    EXEC ChangeSymbolByEntity @Entity = N'Hit', @Symbol = @Symbol;
GO

CREATE OR ALTER PROCEDURE ChangeMissSymbol @Symbol NCHAR(1)
AS
    EXEC ChangeSymbolByEntity @Entity = N'Miss', @Symbol = @Symbol;
GO

CREATE OR ALTER PROCEDURE RestoreSymbolByEntity @Entity NVARCHAR(20)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    BEGIN TRY
        BEGIN TRAN;

        DECLARE @UserLogin NVARCHAR(50) = USER_NAME();

        DELETE FROM Symbols WHERE Entity = @Entity AND Scope = @UserLogin;

        COMMIT TRAN;
        PRINT @Entity + ' symbol restored to default.';
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRAN;
        DECLARE @ErrMsg NVARCHAR(4000) = ERROR_MESSAGE();
        RAISERROR (@ErrMsg, 16, 1);
    END CATCH
END
GO

CREATE OR ALTER PROCEDURE RestoreShipSymbol
AS
    EXEC RestoreSymbolByEntity @Entity = N'Ship';
GO

CREATE OR ALTER PROCEDURE RestoreEmptySymbol
AS
    EXEC RestoreSymbolByEntity @Entity = N'Empty';
GO

CREATE OR ALTER PROCEDURE RestoreHitSymbol
AS
    EXEC RestoreSymbolByEntity @Entity = N'Hit';
GO

CREATE OR ALTER PROCEDURE RestoreMissSymbol
AS
    EXEC RestoreSymbolByEntity @Entity = N'Miss';
GO

CREATE OR ALTER PROCEDURE RestoreAllSymbols
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    BEGIN TRY
        BEGIN TRAN;

        DECLARE @UserLogin NVARCHAR(50) = USER_NAME();
        DECLARE @DeletedCount INT;

        DELETE FROM Symbols WHERE Scope = @UserLogin;

        SET @DeletedCount = @@ROWCOUNT;

        COMMIT TRAN;

        IF @DeletedCount > 0
            PRINT 'All symbols restored to default. (' + CAST(@DeletedCount AS NVARCHAR(10)) +
                  ' custom symbols removed)';
        ELSE
            PRINT 'No custom symbols found. Already using defaults.';

    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRAN;

        DECLARE @ErrMsg NVARCHAR(4000) = ERROR_MESSAGE();
        RAISERROR (@ErrMsg, 16, 1);
    END CATCH
END
GO

CREATE OR ALTER PROCEDURE NotifyPlayerTurn @PlayerLogin NVARCHAR(50)
AS
BEGIN
    DECLARE @DialogHandle UNIQUEIDENTIFIER;
    DECLARE @Message XML = CAST('<turn><player>' + @PlayerLogin + '</player></turn>' AS XML);

    BEGIN DIALOG @DialogHandle
        FROM SERVICE [//BattleShip/TurnService]
        TO SERVICE '//BattleShip/TurnService'
        ON CONTRACT [//BattleShip/TurnContract]
        WITH ENCRYPTION = OFF;

    SEND ON CONVERSATION @DialogHandle
        MESSAGE TYPE [//BattleShip/TurnNotification](@Message);

    END CONVERSATION @DialogHandle;
END
GO

CREATE OR ALTER PROCEDURE WaitForTurn
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @UserLogin NVARCHAR(50) = USER_NAME();
    DECLARE @DialogHandle UNIQUEIDENTIFIER;
    DECLARE @Message VARBINARY(MAX);
    DECLARE @MessageType SYSNAME;
    DECLARE @CurrentTurn NVARCHAR(50);
    DECLARE @GameId UNIQUEIDENTIFIER;

    SELECT @DialogHandle = DialogHandle FROM UserDialogs WHERE UserLogin = @UserLogin;

    IF @DialogHandle IS NULL
        BEGIN
            PRINT 'Session not initialized. Run: EXEC InitializeUserSession';
            RETURN;
        END

    SELECT TOP 1 @GameId = Id, @CurrentTurn = CurrentTurn
    FROM Game
    WHERE (User1Login = @UserLogin OR User2Login = @UserLogin)
      AND IsFinished = 0;

    IF @GameId IS NULL
        BEGIN
            PRINT 'No active game found.';
            EXEC CleanupUserSession;
            RETURN;
        END

    IF @CurrentTurn = @UserLogin
        BEGIN
            PRINT 'It''s already your turn!';
            EXEC PrintBothBoards;
            RETURN;
        END

    PRINT '';
    PRINT 'Waiting for your turn...';

    WHILE 1 = 1
        BEGIN
            WAITFOR (
                RECEIVE TOP (1)
                    @DialogHandle = conversation_handle,
                    @Message = message_body,
                    @MessageType = message_type_name
                    FROM TurnNotificationQueue
                    WHERE conversation_handle = @DialogHandle
                ), TIMEOUT 5000;

            IF @Message IS NOT NULL
                BEGIN
                    SELECT @CurrentTurn = CurrentTurn FROM Game WHERE Id = @GameId;

                    IF @CurrentTurn = @UserLogin
                        BEGIN
                            PRINT '';
                            PRINT '====================================';
                            PRINT 'YOUR TURN!';
                            PRINT '====================================';
                            PRINT '';
                            EXEC PrintBothBoards;
                            RETURN;
                        END
                END
            ELSE
                BEGIN
                    IF NOT EXISTS (SELECT 1 FROM Game WHERE Id = @GameId AND IsFinished = 0)
                        BEGIN
                            PRINT '====================================';
                            PRINT 'All of your ships are destroyed! You lose!';
                            PRINT '====================================';
                            EXEC CleanupUserSession;
                            RETURN;
                        END

                    SELECT @CurrentTurn = CurrentTurn FROM Game WHERE Id = @GameId;

                    IF @CurrentTurn = @UserLogin
                        BEGIN
                            PRINT '';
                            PRINT '====================================';
                            PRINT 'YOUR TURN!';
                            PRINT '====================================';
                            PRINT '';
                            EXEC PrintBothBoards;
                            RETURN;
                        END

                    RAISERROR ('.', 10, 1) WITH NOWAIT;
                END
        END
END
GO

CREATE OR ALTER PROCEDURE InitializeUserSession
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @UserLogin NVARCHAR(50) = USER_NAME();
    DECLARE @DialogHandle UNIQUEIDENTIFIER;

    IF EXISTS (SELECT 1 FROM UserDialogs WHERE UserLogin = @UserLogin)
        BEGIN
            SELECT @DialogHandle = DialogHandle FROM UserDialogs WHERE UserLogin = @UserLogin;
            END CONVERSATION @DialogHandle;
            DELETE FROM UserDialogs WHERE UserLogin = @UserLogin;
        END

    BEGIN DIALOG @DialogHandle
        FROM SERVICE [//BattleShip/TurnService]
        TO SERVICE '//BattleShip/TurnService'
        ON CONTRACT [//BattleShip/TurnContract]
        WITH ENCRYPTION = OFF;

    INSERT INTO UserDialogs (UserLogin, DialogHandle) VALUES (@UserLogin, @DialogHandle);

    PRINT 'Session initialized for ' + @UserLogin;
END
GO

CREATE OR ALTER PROCEDURE NotifyPlayerTurn @PlayerLogin NVARCHAR(50),
                                           @Message NVARCHAR(200)
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @DialogHandle UNIQUEIDENTIFIER;

    SELECT @DialogHandle = DialogHandle FROM UserDialogs WHERE UserLogin = @PlayerLogin;

    IF @DialogHandle IS NULL
        RETURN;

    BEGIN TRY
        SEND ON CONVERSATION @DialogHandle
            MESSAGE TYPE [//BattleShip/TurnNotification]
            (CAST(@Message AS VARBINARY(MAX)));
    END TRY
    BEGIN CATCH
        DELETE FROM UserDialogs WHERE UserLogin = @PlayerLogin;
    END CATCH
END
GO

CREATE OR ALTER PROCEDURE CleanupUserSession
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @UserLogin NVARCHAR(50) = USER_NAME();
    DECLARE @DialogHandle UNIQUEIDENTIFIER;

    SELECT @DialogHandle = DialogHandle
    FROM UserDialogs
    WHERE UserLogin = @UserLogin;

    IF @DialogHandle IS NOT NULL
        BEGIN
            END CONVERSATION @DialogHandle;
            DELETE FROM UserDialogs WHERE UserLogin = @UserLogin;
            PRINT 'Session cleaned up for ' + @UserLogin;
        END
END
GO

CREATE OR ALTER PROCEDURE CheckGameStatus
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @UserLogin NVARCHAR(50) = USER_NAME();
    DECLARE @CurrentTurn NVARCHAR(50);
    DECLARE @GameId UNIQUEIDENTIFIER;
    DECLARE @OpponentLogin NVARCHAR(50);
    DECLARE @IsFinished BIT;
    DECLARE @Winner NVARCHAR(50);

    SELECT TOP 1 @GameId = Id,
                 @CurrentTurn = CurrentTurn,
                 @OpponentLogin = IIF(User1Login = @UserLogin, User2Login, User1Login),
                 @IsFinished = IsFinished,
                 @Winner = Winner
    FROM Game
    WHERE (User1Login = @UserLogin OR User2Login = @UserLogin)
    ORDER BY CreatedAt DESC;

    IF @GameId IS NULL
        BEGIN
            PRINT 'No game found for current user.';
            RETURN;
        END

    IF @IsFinished = 1
        BEGIN
            PRINT '====================================';
            PRINT 'GAME FINISHED';
            PRINT '====================================';
            IF @Winner = @UserLogin
                PRINT 'YOU WON!';
            ELSE
                PRINT 'YOU LOST. Winner: ' + @Winner;
            RETURN;
        END

    PRINT '====================================';
    PRINT 'GAME STATUS';
    PRINT '====================================';
    PRINT 'Your login: ' + @UserLogin;
    PRINT 'Opponent: ' + @OpponentLogin;
    PRINT '';

    IF @CurrentTurn = @UserLogin
        BEGIN
            PRINT 'IT''S YOUR TURN!';
            PRINT '';
            EXEC PrintBothBoards;
        END
    ELSE
        IF @CurrentTurn = @OpponentLogin
            BEGIN
                PRINT 'Waiting for opponent''s move...';
                PRINT 'Run: EXEC WaitForTurn';
            END
        ELSE
            PRINT 'Game not started yet. Waiting for all ships to be placed.';
END
GO

CREATE OR ALTER PROCEDURE CreateGame @GameName NVARCHAR(100),
                                     @GamePassword NVARCHAR(100) = NULL,
                                     @BoardSize SMALLINT = 10,
                                     @ShipLengthSettingsGroupId UNIQUEIDENTIFIER = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    BEGIN TRY
        BEGIN TRAN;

        DECLARE @UserLogin NVARCHAR(50) = USER_NAME();
        DECLARE @GameId UNIQUEIDENTIFIER = NEWID();
        DECLARE @User1BoardId UNIQUEIDENTIFIER = NEWID();
        DECLARE @GameSettingsId UNIQUEIDENTIFIER = NEWID();
        DECLARE @IsPrivate BIT = IIF(@GamePassword IS NOT NULL, 1, 0);
        DECLARE @PasswordHash VARBINARY(64) = NULL;
        DECLARE @PasswordSalt VARBINARY(16) = NULL;

        IF EXISTS (SELECT 1 FROM Game WHERE (User1Login = @UserLogin OR User2Login = @UserLogin) AND IsFinished = 0)
            RAISERROR ('You are already in an active game. Finish or leave it first.', 16, 1);

        IF EXISTS (SELECT 1 FROM Game WHERE GameName = @GameName AND IsFinished = 0)
            RAISERROR ('A game with this name already exists. Choose a different name.', 16, 1);

        IF @GameName IS NULL OR LTRIM(RTRIM(@GameName)) = ''
            RAISERROR ('Game name cannot be empty.', 16, 1);

        IF @GamePassword IS NOT NULL
            BEGIN
                EXEC dbo.GenerateSalt @Salt = @PasswordSalt OUTPUT;
                SET @PasswordHash = dbo.HashPassword(@GamePassword, @PasswordSalt);
            END

        IF @ShipLengthSettingsGroupId IS NULL
            SELECT TOP 1 @ShipLengthSettingsGroupId = Id FROM ShipLengthSettingsGroup ORDER BY Id;

        IF @ShipLengthSettingsGroupId IS NULL
            RAISERROR ('No ship length settings found. Please create default settings first.', 16, 1);

        INSERT INTO GameSettings (Id, BoardSize, ShipLengthSettingsId)
        VALUES (@GameSettingsId, @BoardSize, @ShipLengthSettingsGroupId);

        INSERT INTO Board (Id, UserLogin) VALUES (@User1BoardId, @UserLogin);

        INSERT INTO Game (Id, GameName, GamePassword, GamePasswordSalt, IsPrivate, GameSettingsId, User1Login,
                          User1Board, User2Login, User2Board, CurrentTurn, IsFinished, GameStatus, CreatedAt)
        VALUES (@GameId, @GameName, @PasswordHash, @PasswordSalt, @IsPrivate, @GameSettingsId, @UserLogin,
                @User1BoardId, NULL, NULL, NULL, 0, 'WaitingForPlayer', GETDATE());

        COMMIT TRAN;

        EXEC InitializeUserSession;

        PRINT '====================================';
        PRINT 'GAME CREATED SUCCESSFULLY';
        PRINT '====================================';
        PRINT 'Game Name: ' + @GameName;
        PRINT 'Game ID: ' + CAST(@GameId AS NVARCHAR(50));
        PRINT 'Type: ' + IIF(@IsPrivate = 1, 'Private (Password Protected)', 'Public');
        PRINT 'Board Size: ' + CAST(@BoardSize AS NVARCHAR(10)) + 'x' + CAST(@BoardSize AS NVARCHAR(10));
        PRINT '';
        PRINT 'Waiting for another player to join...';
        PRINT 'You can now set your ships using: EXEC SetShip';
        PRINT '';

    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRAN;
        DECLARE @ErrMsg NVARCHAR(4000) = ERROR_MESSAGE();
        RAISERROR (@ErrMsg, 16, 1);
    END CATCH
END
GO

CREATE OR ALTER PROCEDURE ShowAvailableGames
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @UserLogin NVARCHAR(50) = USER_NAME();

    IF EXISTS (SELECT 1 FROM Game WHERE (User1Login = @UserLogin OR User2Login = @UserLogin) AND IsFinished = 0)
        BEGIN
            PRINT 'You are already in an active game. Leave it first to join another.';
            PRINT '';
            EXEC ShowMyCurrentGame;
            RETURN;
        END

    PRINT '====================================';
    PRINT 'AVAILABLE GAMES';
    PRINT '====================================';
    PRINT '';

    IF EXISTS (SELECT 1 FROM Game WHERE GameStatus = 'WaitingForPlayer' AND IsPrivate = 0 AND IsFinished = 0)
        BEGIN
            PRINT 'PUBLIC GAMES (No password required):';
            PRINT '------------------------------------';

            DECLARE @GameId UNIQUEIDENTIFIER;
            DECLARE @GameName NVARCHAR(100);
            DECLARE @Creator NVARCHAR(50);
            DECLARE @BoardSize SMALLINT;
            DECLARE @CreatedAt DATETIME2;

            DECLARE game_cursor CURSOR FOR
                SELECT g.Id, g.GameName, g.User1Login, gs.BoardSize, g.CreatedAt
                FROM Game g
                         INNER JOIN GameSettings gs ON g.GameSettingsId = gs.Id
                WHERE g.GameStatus = 'WaitingForPlayer'
                  AND g.IsPrivate = 0
                  AND g.IsFinished = 0
                ORDER BY g.CreatedAt DESC;

            OPEN game_cursor;
            FETCH NEXT FROM game_cursor INTO @GameId, @GameName, @Creator, @BoardSize, @CreatedAt;

            WHILE @@FETCH_STATUS = 0
                BEGIN
                    PRINT 'Game: ' + @GameName;
                    PRINT '  ID: ' + CAST(@GameId AS NVARCHAR(50));
                    PRINT '  Creator: ' + @Creator;
                    PRINT '  Board Size: ' + CAST(@BoardSize AS NVARCHAR(10)) + 'x' + CAST(@BoardSize AS NVARCHAR(10));
                    PRINT '  Created: ' + CONVERT(NVARCHAR(30), @CreatedAt, 120);
                    PRINT '  To join: EXEC JoinGameByName @GameId = ''' + CAST(@GameId AS NVARCHAR(50)) + '''';
                    PRINT '';

                    FETCH NEXT FROM game_cursor INTO @GameId, @GameName, @Creator, @BoardSize, @CreatedAt;
                END

            CLOSE game_cursor;
            DEALLOCATE game_cursor;
        END
    ELSE
        BEGIN
            PRINT 'No public games available.';
            PRINT '';
        END

    DECLARE @PrivateCount INT = (SELECT COUNT(*)
                                 FROM Game
                                 WHERE GameStatus = 'WaitingForPlayer'
                                   AND IsPrivate = 1
                                   AND IsFinished = 0);

    IF @PrivateCount > 0
        BEGIN
            PRINT '';
            PRINT 'PRIVATE GAMES: ' + CAST(@PrivateCount AS NVARCHAR(10)) + ' game(s) waiting';
            PRINT 'To join a private game: EXEC JoinGame @GameName = ''name'', @GamePassword = ''password''';
        END

    PRINT '';
    PRINT 'To create a new game: EXEC CreateGame @GameName = ''YourGameName'', @GamePassword = ''optional''';
END
GO

CREATE OR ALTER PROCEDURE ShowMyCurrentGame
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @UserLogin NVARCHAR(50) = USER_NAME();
    DECLARE @GameId UNIQUEIDENTIFIER;
    DECLARE @GameName NVARCHAR(100);
    DECLARE @IsPrivate BIT;
    DECLARE @User1Login NVARCHAR(50);
    DECLARE @User2Login NVARCHAR(50);
    DECLARE @GameStatus NVARCHAR(20);
    DECLARE @CurrentTurn NVARCHAR(50);
    DECLARE @BoardSize SMALLINT;

    SELECT TOP 1 @GameId = g.Id,
                 @GameName = g.GameName,
                 @IsPrivate = g.IsPrivate,
                 @User1Login = g.User1Login,
                 @User2Login = g.User2Login,
                 @GameStatus = g.GameStatus,
                 @CurrentTurn = g.CurrentTurn,
                 @BoardSize = gs.BoardSize
    FROM Game g
             INNER JOIN GameSettings gs ON g.GameSettingsId = gs.Id
    WHERE (g.User1Login = @UserLogin OR g.User2Login = @UserLogin)
      AND g.IsFinished = 0
    ORDER BY g.CreatedAt DESC;

    IF @GameId IS NULL
        BEGIN
            PRINT 'You are not in any active game.';
            PRINT 'Use: EXEC ShowAvailableGames or EXEC CreateGame';
            RETURN;
        END

    PRINT '====================================';
    PRINT 'YOUR CURRENT GAME';
    PRINT '====================================';
    PRINT 'Game Name: ' + @GameName;
    PRINT 'Game ID: ' + CAST(@GameId AS NVARCHAR(50));
    PRINT 'Type: ' + IIF(@IsPrivate = 1, 'Private', 'Public');
    PRINT 'Board Size: ' + CAST(@BoardSize AS NVARCHAR(10)) + 'x' + CAST(@BoardSize AS NVARCHAR(10));
    PRINT 'Status: ' + @GameStatus;
    PRINT '';
    PRINT 'Player 1: ' + @User1Login;
    PRINT 'Player 2: ' + ISNULL(@User2Login, '(Waiting...)');
    PRINT '';

    IF @GameStatus = 'WaitingForPlayer'
        BEGIN
            PRINT 'Waiting for another player to join...';
            PRINT 'You can set your ships while waiting.';
        END
    ELSE
        IF @GameStatus = 'InProgress'
            BEGIN
                IF @CurrentTurn = @UserLogin
                    PRINT 'IT''S YOUR TURN!';
                ELSE
                    PRINT 'Waiting for opponent''s move...';

                PRINT '';
                EXEC PrintBothBoards;
            END
END
GO

CREATE OR ALTER PROCEDURE JoinGameByName @GameId UNIQUEIDENTIFIER
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    BEGIN TRY
        BEGIN TRAN;

        DECLARE @UserLogin NVARCHAR(50) = USER_NAME();
        DECLARE @User2BoardId UNIQUEIDENTIFIER = NEWID();
        DECLARE @GameName NVARCHAR(100);
        DECLARE @IsPrivate BIT;
        DECLARE @User1Login NVARCHAR(50);
        DECLARE @GamePassword NVARCHAR(100);

        IF EXISTS (SELECT 1 FROM Game WHERE (User1Login = @UserLogin OR User2Login = @UserLogin) AND IsFinished = 0)
            RAISERROR ('You are already in an active game. Leave it first.', 16, 1);

        SELECT @GameName = GameName,
               @IsPrivate = IsPrivate,
               @User1Login = User1Login,
               @GamePassword = GamePassword
        FROM Game
        WHERE Id = @GameId
          AND IsFinished = 0
          AND GameStatus = 'WaitingForPlayer';

        IF @GameName IS NULL
            RAISERROR ('Game not found or not available to join.', 16, 1);

        IF @User1Login = @UserLogin
            RAISERROR ('You cannot join your own game.', 16, 1);

        IF @IsPrivate = 1
            RAISERROR ('This is a private game. Use JoinGame with password.', 16, 1);

        INSERT INTO Board (Id, UserLogin) VALUES (@User2BoardId, @UserLogin);

        UPDATE Game
        SET User2Login = @UserLogin,
            User2Board = @User2BoardId,
            GameStatus = 'InProgress'
        WHERE Id = @GameId;

        COMMIT TRAN;

        EXEC InitializeUserSession;

        PRINT '====================================';
        PRINT 'JOINED GAME SUCCESSFULLY';
        PRINT '====================================';
        PRINT 'Game Name: ' + @GameName;
        PRINT 'Opponent: ' + @User1Login;
        PRINT '';
        PRINT 'You can now set your ships using: EXEC SetShip';
        PRINT '';

        EXEC NotifyPlayerTurn @User1Login, 'Player joined your game!';

    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRAN;

        DECLARE @ErrMsg NVARCHAR(4000) = ERROR_MESSAGE();
        RAISERROR (@ErrMsg, 16, 1);
    END CATCH
END
GO

CREATE OR ALTER PROCEDURE JoinGame @GameName NVARCHAR(100),
                                   @GamePassword NVARCHAR(100) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    BEGIN TRY
        BEGIN TRAN;

        DECLARE @UserLogin NVARCHAR(50) = USER_NAME();
        DECLARE @User2BoardId UNIQUEIDENTIFIER = NEWID();
        DECLARE @GameId UNIQUEIDENTIFIER;
        DECLARE @IsPrivate BIT;
        DECLARE @User1Login NVARCHAR(50);
        DECLARE @StoredPasswordHash VARBINARY(64);
        DECLARE @StoredPasswordSalt VARBINARY(16);

        IF EXISTS (SELECT 1 FROM Game WHERE (User1Login = @UserLogin OR User2Login = @UserLogin) AND IsFinished = 0)
            RAISERROR ('You are already in an active game. Leave it first.', 16, 1);

        SELECT @GameId = Id,
               @IsPrivate = IsPrivate,
               @User1Login = User1Login,
               @StoredPasswordHash = GamePassword,
               @StoredPasswordSalt = GamePasswordSalt
        FROM Game
        WHERE GameName = @GameName
          AND IsFinished = 0
          AND GameStatus = 'WaitingForPlayer';

        IF @GameId IS NULL
            RAISERROR ('Game not found or not available to join.', 16, 1);

        IF @User1Login = @UserLogin
            RAISERROR ('You cannot join your own game.', 16, 1);

        IF @IsPrivate = 1
            BEGIN
                IF @GamePassword IS NULL
                    RAISERROR ('Password required for private game.', 16, 1);

                IF dbo.VerifyPassword(@GamePassword, @StoredPasswordHash, @StoredPasswordSalt) = 0
                    RAISERROR ('Incorrect password for private game.', 16, 1);
            END

        INSERT INTO Board (Id, UserLogin) VALUES (@User2BoardId, @UserLogin);

        UPDATE Game
        SET User2Login = @UserLogin,
            User2Board = @User2BoardId,
            GameStatus = 'InProgress'
        WHERE Id = @GameId;

        COMMIT TRAN;

        EXEC InitializeUserSession;

        PRINT '====================================';
        PRINT 'JOINED GAME SUCCESSFULLY';
        PRINT '====================================';
        PRINT 'Game Name: ' + @GameName;
        PRINT 'Game ID: ' + CAST(@GameId AS NVARCHAR(50));
        PRINT 'Opponent: ' + @User1Login;
        PRINT '';
        PRINT 'You can now set your ships using: EXEC SetShip';
        PRINT '';

        EXEC NotifyPlayerTurn @User1Login, 'Player joined your game!';
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRAN;

        DECLARE @ErrMsg NVARCHAR(4000) = ERROR_MESSAGE();
        RAISERROR (@ErrMsg, 16, 1);
    END CATCH
END
GO

CREATE OR ALTER PROCEDURE LeaveGame
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    BEGIN TRY
        BEGIN TRAN;

        DECLARE @UserLogin NVARCHAR(50) = USER_NAME();
        DECLARE @GameId UNIQUEIDENTIFIER;
        DECLARE @GameName NVARCHAR(100);
        DECLARE @User1Login NVARCHAR(50);
        DECLARE @User2Login NVARCHAR(50);
        DECLARE @OpponentLogin NVARCHAR(50);

        SELECT TOP 1 @GameId = Id,
                     @GameName = GameName,
                     @User1Login = User1Login,
                     @User2Login = User2Login
        FROM Game
        WHERE (User1Login = @UserLogin OR User2Login = @UserLogin)
          AND IsFinished = 0;

        IF @GameId IS NULL
            BEGIN
                PRINT 'You are not in any active game.';
                COMMIT TRAN;
                EXEC CleanupUserSession;
                RETURN;
            END

        SET @OpponentLogin = IIF(@User1Login = @UserLogin, @User2Login, @User1Login);

        IF @User2Login IS NULL
            BEGIN
                DELETE FROM ShipEntry WHERE UserLogin = @UserLogin;
                DELETE FROM Ship WHERE UserLogin = @UserLogin;
                DELETE
                FROM Board
                WHERE UserLogin = @UserLogin
                  AND Id IN (SELECT User1Board FROM Game WHERE Id = @GameId);

                DECLARE @SettingsId UNIQUEIDENTIFIER = (SELECT GameSettingsId FROM Game WHERE Id = @GameId);
                DELETE FROM Game WHERE Id = @GameId;
                DELETE FROM GameSettings WHERE Id = @SettingsId;

                COMMIT TRAN;
                PRINT 'Game "' + @GameName + '" deleted (no opponent had joined).';

                EXEC CleanupUserSession;
                RETURN;
            END

        UPDATE Game
        SET IsFinished  = 1,
            Winner      = @OpponentLogin,
            GameStatus  = 'Finished',
            CurrentTurn = NULL
        WHERE Id = @GameId;

        COMMIT TRAN;

        PRINT '====================================';
        PRINT 'YOU HAVE LEFT THE GAME';
        PRINT '====================================';
        PRINT 'Game: ' + @GameName;
        PRINT 'You forfeited. Winner: ' + @OpponentLogin;
        PRINT '';

        EXEC CleanupUserSession;

        IF @OpponentLogin IS NOT NULL
            EXEC NotifyPlayerTurn @OpponentLogin, 'Opponent left the game. You win!';

    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRAN;
        DECLARE @ErrMsg NVARCHAR(4000) = ERROR_MESSAGE();
        RAISERROR (@ErrMsg, 16, 1);
    END CATCH
END
GO

CREATE OR ALTER PROCEDURE HowTo
AS
BEGIN
    PRINT '====================================';
    PRINT '               HOW TO';
    PRINT '====================================';
    PRINT '';
    PRINT 'Categories:';
    PRINT '1. HowToPlay';
    PRINT '2. HowToChangeSettings';
    PRINT '3. HowToViewGames';
    PRINT '4. GameRules';
    PRINT '';
    PRINT 'To view detailed instructions for a category, execute its procedure:';
    PRINT '  - EXEC HowToPlay;';
    PRINT '  - EXEC HowToChangeSettings;';
    PRINT '  - EXEC HowToViewGames;';
    PRINT '  - EXEC GameRules;';
    PRINT '  - EXEC ShowAllFunctions;';
    PRINT '';
END
GO

CREATE OR ALTER PROCEDURE HowToPlay
AS
BEGIN
    PRINT '====================================';
    PRINT '            HOW TO PLAY';
    PRINT '====================================';
    PRINT '';
    PRINT '1. Create or join a game:';
    PRINT '   - EXEC CreateGame @GameName = ''MyGame'', @GamePassword = ''1234'';';
    PRINT '   - EXEC JoinGame @GameName = ''MyGame'', @GamePassword = ''1234'';';
    PRINT '';
    PRINT '2. Place your ships:';
    PRINT '   - EXEC SetShip @Row = 3, @Col = ''C'', @Length = 4, @Orientation = ''H'';';
    PRINT '';
    PRINT '3. Take your turn:';
    PRINT '   - EXEC TakeShot @Row = 5, @Col = ''D'';';
    PRINT '   - EXEC CheckGameStatus;';
    PRINT '';
    PRINT '4. View your current game: EXEC ShowMyCurrentGame;';
END
GO

CREATE OR ALTER PROCEDURE HowToChangeSettings
AS
BEGIN
    PRINT '====================================';
    PRINT '       HOW TO CHANGE SETTINGS';
    PRINT '====================================';
    PRINT '';
    PRINT 'Change symbols:';
    PRINT '  - Ship: EXEC ChangeShipSymbol @Symbol = ''S'';';
    PRINT '  - Empty: EXEC ChangeEmptySymbol @Symbol = ''.'';';
    PRINT '  - Hit: EXEC ChangeHitSymbol @Symbol = ''X'';';
    PRINT '  - Miss: EXEC ChangeMissSymbol @Symbol = ''O'';';
    PRINT '';
    PRINT 'Restore defaults:';
    PRINT '  - Ship: EXEC RestoreShipSymbol;';
    PRINT '  - Empty: EXEC RestoreEmptySymbol;';
    PRINT '  - Hit: EXEC RestoreHitSymbol;';
    PRINT '  - Miss: EXEC RestoreMissSymbol;';
    PRINT '  - All symbols: EXEC RestoreAllSymbols;';
END
GO

CREATE OR ALTER PROCEDURE HowToViewGames
AS
BEGIN
    PRINT '====================================';
    PRINT '         HOW TO VIEW GAMES';
    PRINT '====================================';
    PRINT '';
    PRINT '1. Show all available games: EXEC ShowAvailableGames;';
    PRINT '2. Join a game by ID: EXEC JoinGameByName @GameId = ''[GUID]'';';
    PRINT '3. Show your current game: EXEC ShowMyCurrentGame;';
END
GO

CREATE OR ALTER PROCEDURE GameRules
AS
BEGIN
    PRINT '====================================';
    PRINT '            GAME RULES';
    PRINT '====================================';
    PRINT '';
    PRINT N'1. Players alternate turns firing at coordinates on the opponent’s board.';
    PRINT '2. Ships cannot overlap or extend outside the board.';
    PRINT '3. Hits and misses are marked with your chosen symbols.';
    PRINT '4. First player to sink all enemy ships wins.';
    PRINT '5. Board size and ship lengths are set when creating the game.';
    PRINT '6. Symbols can be customized anytime during the game.';
END
GO

CREATE OR ALTER PROCEDURE ShowAllFunctions
AS
BEGIN
    PRINT '====================================';
    PRINT '        AVAILABLE FUNCTIONS';
    PRINT '====================================';
    PRINT '';

    PRINT '1.  HowTo                 - Shows the table of contents for all game guides.';
    PRINT '2.  HowToPlay             - Instructions on creating/joining games, placing ships, taking shots.';
    PRINT '3.  HowToChangeSettings   - How to change or restore symbols for ship, empty, hit, and miss.';
    PRINT '4.  HowToViewGames        - How to list available games and join a game.';
    PRINT '5.  GameRules             - Basic rules and gameplay logic.';
    PRINT '';
    PRINT '6.  CreateGame            - Create a new game with optional password and board settings.';
    PRINT '7.  JoinGame              - Join a game by name with optional password.';
    PRINT '8.  JoinGameByName        - Join a game using its unique GameId.';
    PRINT '9.  ShowAvailableGames    - List all available games you can join.';
    PRINT '10. ShowMyCurrentGame     - Show details of the current game you are in.';
    PRINT '11. SetShip               - Place a ship on your board at a specified row/column, length, and orientation.';
    PRINT '12. ValidateShip          - Check if a ship placement is valid on your board.';
    PRINT '13. TakeShot              - Fire a shot at the opponent''s board.';
    PRINT '14. PrintBothBoards       - Display both your and opponent''s boards.';
    PRINT '15. PrintMyBoard          - Display only your board.';
    PRINT '16. ChangeShipSymbol      - Change the symbol representing ships.';
    PRINT '17. ChangeEmptySymbol     - Change the symbol for empty cells.';
    PRINT '18. ChangeHitSymbol       - Change the symbol for hits.';
    PRINT '19. ChangeMissSymbol      - Change the symbol for misses.';
    PRINT '20. RestoreShipSymbol     - Restore the default ship symbol.';
    PRINT '21. RestoreEmptySymbol    - Restore the default empty symbol.';
    PRINT '22. RestoreHitSymbol      - Restore the default hit symbol.';
    PRINT '23. RestoreMissSymbol     - Restore the default miss symbol.';
    PRINT '24. RestoreAllSymbols     - Restore all symbols to default.';
    PRINT '25. WaitForTurn           - Wait until it is your turn to play.';
    PRINT '26. CheckGameStatus       - Check if the game is ongoing or finished.';
    PRINT '27. LeaveGame             - Leave the current game.';
END
GO

USE master;
GO

CREATE OR ALTER PROCEDURE HowToRegister
AS
BEGIN
    PRINT '====================================';
    PRINT ' HOW TO REGISTER FOR BATTLESHIP';
    PRINT '====================================';
    PRINT '';
    PRINT 'STEP 1: Connect as Administrator';
    PRINT '  - Open SQLCMD or your SQL client.';
    PRINT '  - Connect using the SA account or an account with permission to create logins.';
    PRINT '';
    PRINT '    Example:';
    PRINT '    sqlcmd -S [your-server-name],1433 -U sa -P [YourAdminPassword]';
    PRINT '';
    PRINT 'STEP 2: Create your login and user';
    PRINT '  - Execute the following procedure in the master database:';
    PRINT '';
    PRINT '    EXEC CreateLoginAndUser';
    PRINT '        @LoginName = ''YourUsername'',';
    PRINT '        @Password = ''StrongP@ssw0rd!'';';
    PRINT '';
    PRINT 'STEP 3: Disconnect from the admin/registration session';
    PRINT '';
    PRINT 'STEP 4: Reconnect with your new credentials';
    PRINT '  Example:';
    PRINT '    sqlcmd -S [your-server-name],1433 -U YourUsername -P StrongP@ssw0rd!';
    PRINT '';
    PRINT '  You will now connect directly to the BattleShip database.';
    PRINT '';
    PRINT 'STEP 5: Start playing!';
    PRINT '  You can now execute any of the game procedures, for example:';
    PRINT '    HowToPlay;';
    PRINT '    GO';
    PRINT '';
    PRINT '------------------------------------';
    PRINT '  Requirements for Registration:';
    PRINT '------------------------------------';
    PRINT '  - Username: at least 3 characters (letters, numbers, or underscore)';
    PRINT '  - Password: at least 8 characters, must include:';
    PRINT '      * One uppercase letter';
    PRINT '      * One lowercase letter';
    PRINT '      * One number';
    PRINT '      * One special character';
    PRINT '';
    PRINT '  - Password should not be a dictionary word, personal name, command name, or user/computer name. ';
    PRINT '  Example of a valid password: StrongP@ssw0rd!';
    PRINT '';
    PRINT '====================================';
    PRINT '  You are now ready to play Battleship!';
    PRINT '====================================';
END
GO

CREATE OR ALTER PROCEDURE dbo.CreateLoginAndUser @LoginName NVARCHAR(128),
                                                 @Password NVARCHAR(128)
AS
BEGIN
    SET NOCOUNT ON;

    IF LEN(@LoginName) < 3
        RAISERROR ('Login name must be at least 3 characters long.', 16, 1);

    IF LEN(@Password) < 8
        RAISERROR ('Password must be at least 8 characters long.', 16, 1);

    IF @Password NOT LIKE '%[A-Z]%' OR @Password NOT LIKE '%[a-z]%'
        OR @Password NOT LIKE '%[0-9]%' OR @Password NOT LIKE '%[^a-zA-Z0-9]%'
        RAISERROR ('Password must include at least one uppercase, one lowercase, one digit, and one special character.', 16, 1);

    DECLARE @Sql NVARCHAR(MAX);

    IF NOT EXISTS (SELECT 1 FROM sys.server_principals WHERE name = @LoginName)
        BEGIN
            BEGIN TRY
                SET @Sql = N'CREATE LOGIN [' + @LoginName + N'] WITH PASSWORD = N''' + @Password +
                           N''', DEFAULT_DATABASE = [Battleship];';
                EXEC (@Sql);
                PRINT 'Login created successfully.';
            END TRY
            BEGIN CATCH
                PRINT 'Error creating login:';
                PRINT ERROR_MESSAGE();
                RETURN;
            END CATCH
        END
    ELSE
        PRINT 'Login already exists.';

    SET @Sql = N'
            USE [Battleship];
            IF NOT EXISTS (SELECT 1 FROM sys.database_principals WHERE name = N''' + @LoginName + N''')
            BEGIN
                CREATE USER [' + @LoginName + N'] FOR LOGIN [' + @LoginName + N'];

                DENY SELECT, INSERT, UPDATE, DELETE ON DATABASE::[Battleship] TO [' + @LoginName + N'];

                GRANT EXECUTE ON dbo.SetShip TO [' + @LoginName + N'];
                GRANT EXECUTE ON dbo.PrintMyBoard TO [' + @LoginName + N'];
                GRANT EXECUTE ON dbo.PrintBothBoards TO [' + @LoginName + N'];
                GRANT EXECUTE ON dbo.TakeShot TO [' + @LoginName + N'];
                GRANT EXECUTE ON dbo.ChangeMissSymbol TO [' + @LoginName + N'];
                GRANT EXECUTE ON dbo.ChangeHitSymbol TO [' + @LoginName + N'];
                GRANT EXECUTE ON dbo.ChangeShipSymbol TO [' + @LoginName + N'];
                GRANT EXECUTE ON dbo.ChangeEmptySymbol TO [' + @LoginName + N'];
                GRANT EXECUTE ON dbo.RestoreHitSymbol TO [' + @LoginName + N'];
                GRANT EXECUTE ON dbo.RestoreAllSymbols TO [' + @LoginName + N'];
                GRANT EXECUTE ON dbo.RestoreMissSymbol TO [' + @LoginName + N'];
                GRANT EXECUTE ON dbo.RestoreShipSymbol TO [' + @LoginName + N'];
                GRANT EXECUTE ON dbo.RestoreEmptySymbol TO [' + @LoginName + N'];
                GRANT EXECUTE ON dbo.CheckGameStatus TO [' + @LoginName + N'];
                GRANT EXECUTE ON dbo.CreateGame TO [' + @LoginName + N'];
                GRANT EXECUTE ON dbo.JoinGame TO [' + @LoginName + N'];
                GRANT EXECUTE ON dbo.JoinGameByName TO [' + @LoginName + N'];
                GRANT EXECUTE ON dbo.ShowAvailableGames TO [' + @LoginName + N'];
                GRANT EXECUTE ON dbo.ShowMyCurrentGame TO [' + @LoginName + N'];
                GRANT EXECUTE ON dbo.LeaveGame TO [' + @LoginName + N'];
                GRANT EXECUTE ON dbo.HowTo TO [' + @LoginName + N'];
                GRANT EXECUTE ON dbo.HowToPlay TO [' + @LoginName + N'];
                GRANT EXECUTE ON dbo.HowToChangeSettings TO [' + @LoginName + N'];
                GRANT EXECUTE ON dbo.HowToViewGames TO [' + @LoginName + N'];
                GRANT EXECUTE ON dbo.GameRules TO [' + @LoginName + N'];
                GRANT EXECUTE ON dbo.ShowAllFunctions TO [' + @LoginName + N'];
            END
        ELSE
            PRINT ''User already exists in Battleship.'';
    ';
    BEGIN TRY
        EXEC (@Sql);
    END TRY
    BEGIN CATCH
        PRINT 'Error creating user or granting permissions in Battleship:';
        PRINT ERROR_MESSAGE();
        RETURN;
    END CATCH

    PRINT 'User linked to login and permissions granted successfully.';
END;
GO
