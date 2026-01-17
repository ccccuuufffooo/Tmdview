unit mdview;

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, Controls, Graphics, StdCtrls, Forms, Types, Math,
  LCLIntf, LCLType, Clipbrd, fphttpclient, opensslsockets, fpreadpng, fpreadjpeg;

type
  TMdStyle = (msNormal, msBold, msItalic, msCode, msHeader1, msHeader2, msHeader3, 
              msImage, msTable, msQuote, msList, msLink, msHR, msCodeBlock,
              msUnderline, msStrike, msSub, msSup);

  TMdSpan = record
    Text: string;
    Style: TMdStyle;
    BaseStyle: TMdStyle;
    Rect: TRect;
    ImageUrl: string; // Used for both images and link URLs
    SourceStart, SourceLen: Integer;
    FontColor: TColor; // Added for <font color="...">
  end;

  TCodeBlockPart = (cbNone, cbFirst, cbMiddle, cbLast, cbSingle);

  TMdLine = class
  public
    Spans: array of TMdSpan;
    Top: Integer; // Top position of the line
    Height: Integer;
    MaxAscent: Integer;
    MaxDescent: Integer;
    IsTableHeader: Boolean;
    CodeBlockPart: TCodeBlockPart;
    Alignment: TAlignment; // Added for horizontal alignment
    constructor Create;
  end;

  TMdImageItem = class
    Picture: TPicture;
    Loading: Boolean;
    constructor Create;
    destructor Destroy; override;
  end;

  TMdView = class(TCustomControl)
  private
    FText: string;
    FLines: TList; // List of TMdLine
    FVScrollBar: TScrollBar;
    FUpdating: Boolean;
    FUpdateCount: Integer;
    FNeedsScrollToBottom: Boolean;
    FContentHeight: Integer;
    FLayoutStringList: TStringList;
    FImageCache: TStringList; // Maps URL to TMdImageItem
    FFontCache: TStringList; // Cache for TextExtent
    FSelectionStartLine, FSelectionStartSpan, FSelectionStartChar: Integer;
    FSelectionEndLine, FSelectionEndSpan, FSelectionEndChar: Integer;
    FSelecting: Boolean;

    procedure SetText(const AValue: string);
    procedure UpdateLayout;
    procedure ScrollBarScroll(Sender: TObject; ScrollCode: TScrollCode; var ScrollPos: Integer);
    procedure ClearLines;
    procedure LoadImageAsync(const AUrl: string);
    function HtmlColorToTColor(const AHtmColor: string): TColor;
    function GetScaledFontSize(ASize: Integer): Integer;
  protected
    procedure Paint; override;
    procedure Resize; override;
    function DoMouseWheel(Shift: TShiftState; WheelDelta: Integer; MousePos: TPoint): Boolean; override;
    procedure MouseDown(Button: TMouseButton; Shift: TShiftState; X, Y: Integer); override;
    procedure MouseMove(Shift: TShiftState; X, Y: Integer); override;
    procedure MouseUp(Button: TMouseButton; Shift: TShiftState; X, Y: Integer); override;
    procedure KeyDown(var Key: Word; Shift: TShiftState); override;
  public
    constructor Create(AOwner: TComponent); override;
    destructor Destroy; override;
    procedure BeginUpdate;
    procedure EndUpdate;
    procedure AppendText(const AText: string);
    procedure CopySelection;
    property Text: string read FText write SetText;
  published
    property Align;
    property Anchors;
    property BorderSpacing;
    property Color;
    property Enabled;
    property Font;
    property ParentColor;
    property ParentFont;
    property ParentShowHint;
    property PopupMenu;
    property ShowHint;
    property Visible;
  end;

implementation

{ TMdLine }

constructor TMdLine.Create;
begin
  SetLength(Spans, 0);
  Height := 0;
  MaxAscent := 0;
  MaxDescent := 0;
  IsTableHeader := False;
  CodeBlockPart := cbNone;
  Alignment := taLeftJustify;
end;

{ TMdImageItem }

constructor TMdImageItem.Create;
begin
  Picture := TPicture.Create;
  Loading := False;
end;

destructor TMdImageItem.Destroy;
begin
  Picture.Free;
  inherited Destroy;
end;

{ TMdView }

constructor TMdView.Create(AOwner: TComponent);
begin
  inherited Create(AOwner);
  DoubleBuffered := True;
  ControlStyle := ControlStyle + [csOpaque, csDoubleClicks];
  Width := 300;
  Height := 200;
  Color := clWhite;
  
  // Set default font properties
  Font.Size := 11;
  Font.Color := clBlack;
  
  FLines := TList.Create;
  FImageCache := TStringList.Create;
  FImageCache.Sorted := True;
  FImageCache.Duplicates := dupIgnore;
  FFontCache := TStringList.Create;
  FFontCache.Sorted := True;
  FLayoutStringList := TStringList.Create;
  
  FVScrollBar := TScrollBar.Create(Self);
  FVScrollBar.Kind := sbVertical;
  FVScrollBar.Parent := Self;
  FVScrollBar.Align := alRight;
  FVScrollBar.OnScroll := @ScrollBarScroll;
  
  FText := '';
  FSelectionStartLine := -1;
  FSelectionEndLine := -1;
end;

destructor TMdView.Destroy;
var
  i: Integer;
begin
  ClearLines;
  FLines.Free;
  for i := 0 to FImageCache.Count - 1 do
    FImageCache.Objects[i].Free;
  FImageCache.Free;
  FFontCache.Free;
  FLayoutStringList.Free;
  inherited Destroy;
end;

procedure TMdView.ClearLines;
var
  i: Integer;
begin
  for i := 0 to FLines.Count - 1 do
    TMdLine(FLines[i]).Free;
  FLines.Clear;
end;

procedure TMdView.SetText(const AValue: string);
begin
  if FText <> AValue then
  begin
    FText := AValue;
    if FUpdateCount = 0 then
      UpdateLayout;
  end;
end;

procedure TMdView.BeginUpdate;
begin
  Inc(FUpdateCount);
end;

procedure TMdView.EndUpdate;
begin
  if FUpdateCount > 0 then
  begin
    Dec(FUpdateCount);
    if FUpdateCount = 0 then
    begin
      UpdateLayout;
      if FNeedsScrollToBottom then
      begin
        if FVScrollBar.Visible then
          FVScrollBar.Position := FVScrollBar.Max;
        FNeedsScrollToBottom := False;
      end;
    end;
  end;
end;

procedure TMdView.AppendText(const AText: string);
begin
  FText := FText + AText;
  if FUpdateCount = 0 then
  begin
    UpdateLayout;
    // Scroll to bottom
    if FVScrollBar.Visible then
      FVScrollBar.Position := FVScrollBar.Max;
  end
  else
    FNeedsScrollToBottom := True;
end;

procedure TMdView.UpdateLayout;
var
  CurrX, CurrY: Integer;
  MaxW: Integer;
  Line: TMdLine;
  LineMargin: Integer;
  
  procedure FinishLine;
  var
    LineW, OffsetX, m: Integer;
  begin
    if (Line = nil) or (Length(Line.Spans) = 0) then Exit;
    
    if Line.Alignment <> taLeftJustify then
    begin
      LineW := Line.Spans[High(Line.Spans)].Rect.Right - Line.Spans[0].Rect.Left;
      OffsetX := 0;
      if Line.Alignment = taCenter then
        OffsetX := (MaxW - LineW) div 2
      else if Line.Alignment = taRightJustify then
        OffsetX := MaxW - LineW;
        
      if OffsetX > 0 then
      begin
        for m := 0 to High(Line.Spans) do
        begin
          Line.Spans[m].Rect.Left := Line.Spans[m].Rect.Left + OffsetX;
          Line.Spans[m].Rect.Right := Line.Spans[m].Rect.Right + OffsetX;
        end;
      end;
    end;

    FLines.Add(Line);
      CurrY := CurrY + Line.Height + Round(Line.Height * 0.3);
      Line := TMdLine.Create;
      Line.Top := CurrY;
      CurrX := LineMargin;
  end;
  
  procedure AddSpan(const AText: string; AStyle: TMdStyle; ASourceStart, ASourceLen: Integer; AImageUrl: string = ''; ABaseStyle: TMdStyle = msNormal; AColor: TColor = clNone);
  var
    Size: TSize;
    Span: TMdSpan;
    RemainingText, Word: string;
    p: Integer;
    TM: TLCLTextMetric;
    SpanAscent, SpanDescent: Integer;
    
    procedure ApplyStyle(S: TMdStyle);
    begin
      case S of
        msHeader1: begin
          Canvas.Font.Size := GetScaledFontSize(18);
          Canvas.Font.Style := Canvas.Font.Style + [fsBold];
        end;
        msHeader2: begin
          Canvas.Font.Size := GetScaledFontSize(14);
          Canvas.Font.Style := Canvas.Font.Style + [fsBold];
        end;
        msHeader3: begin
          Canvas.Font.Size := GetScaledFontSize(12);
          Canvas.Font.Style := Canvas.Font.Style + [fsBold];
        end;
        msBold: Canvas.Font.Style := Canvas.Font.Style + [fsBold];
        msItalic: Canvas.Font.Style := Canvas.Font.Style + [fsItalic];
        msUnderline: Canvas.Font.Style := Canvas.Font.Style + [fsUnderline];
        msStrike: Canvas.Font.Style := Canvas.Font.Style + [fsStrikeOut];
        msSub, msSup: begin
          Canvas.Font.Size := GetScaledFontSize(Max(6, Self.Font.Size - 4));
        end;
        msCode: begin
          Canvas.Font.Name := 'Courier New';
          Canvas.Font.Color := clRed;
        end;
        msTable: begin
          Canvas.Font.Name := 'Courier New';
          Canvas.Font.Color := clBlue;
        end;
        msQuote: begin
          Canvas.Font.Style := Canvas.Font.Style + [fsItalic];
          Canvas.Font.Color := $00606060;
        end;
        msList: begin
        end;
        msLink: begin
          Canvas.Font.Style := Canvas.Font.Style + [fsUnderline];
          Canvas.Font.Color := clBlue;
        end;
        msCodeBlock: begin
          Canvas.Font.Name := 'Courier New';
          Canvas.Font.Color := clBlack;
        end;
      end;
    end;

    function GetCachedTextExtent(const AText: string): TSize;
    var
      Key: string;
      p: Integer;
      StyleVal: Byte;
    begin
      StyleVal := 0;
      if fsBold in Canvas.Font.Style then StyleVal := StyleVal or 1;
      if fsItalic in Canvas.Font.Style then StyleVal := StyleVal or 2;
      if fsUnderline in Canvas.Font.Style then StyleVal := StyleVal or 4;
      if fsStrikeOut in Canvas.Font.Style then StyleVal := StyleVal or 8;
      
      Key := Canvas.Font.Name + '_' + IntToStr(Canvas.Font.Size) + '_' + 
             IntToStr(StyleVal) + '_' + AText;
      p := FFontCache.IndexOf(Key);
      if p >= 0 then
      begin
        Result.cx := LongInt(PtrInt(FFontCache.Objects[p]));
        Result.cy := LongInt(PtrInt(FFontCache.Objects[p]) shr 32);
      end
      else
      begin
        Result := Canvas.TextExtent(AText);
        FFontCache.AddObject(Key, TObject(PtrInt(Result.cx) or (PtrInt(Result.cy) shl 32)));
      end;
    end;
    
  begin
    if (Canvas = nil) then Exit;
    
    // Reset to default font properties before applying style
    Canvas.Font.Name := Self.Font.Name;
    Canvas.Font.Size := Self.Font.Size;
    Canvas.Font.Style := Self.Font.Style;
    Canvas.Font.Color := Self.Font.Color;
    
    // Apply base style first, then specific style
    ApplyStyle(ABaseStyle);
    ApplyStyle(AStyle);
    
    // Handle explicit color
    if AColor <> clNone then
      Canvas.Font.Color := AColor;
    
    // Some styles might override name/color after the case
    if (AStyle in [msCode, msTable, msCodeBlock]) or (ABaseStyle in [msCode, msTable, msCodeBlock]) then
    begin
       // Keep the Courier New set above
    end
    else
    begin
       if not (AStyle in [msQuote, msLink]) and not (ABaseStyle in [msQuote, msLink]) and (AColor = clNone) then
         Canvas.Font.Color := Self.Font.Color;
    end;

    Canvas.GetTextMetrics(TM);
    SpanAscent := TM.Height - TM.Descender;
    if TM.Descender < 0 then
      SpanDescent := -TM.Descender
    else
      SpanDescent := TM.Descender;
    
    // Adjust Ascent/Descent for Sub/Sup to ensure line height and baseline are correct
    if AStyle = msSub then
      SpanDescent := SpanDescent + (SpanAscent div 2)
    else if AStyle = msSup then
      SpanAscent := SpanAscent + (SpanAscent div 2);

    RemainingText := AText;
    if (RemainingText = '') and (AStyle <> msImage) then
    begin
       Size := GetCachedTextExtent(' ');
       Line.MaxAscent := Max(Line.MaxAscent, SpanAscent);
       Line.MaxDescent := Max(Line.MaxDescent, SpanDescent);
       Line.Height := Max(Line.Height, Line.MaxAscent + Line.MaxDescent);
       Exit;
    end;

    // Image handling
    if AStyle = msImage then
    begin
      Size.cx := 100; Size.cy := 60; // Placeholder
      if AImageUrl <> '' then
      begin
        p := FImageCache.IndexOf(AImageUrl);
        if p >= 0 then
        begin
          if TMdImageItem(FImageCache.Objects[p]).Picture.Width > 0 then
          begin
            Size.cx := Min(TMdImageItem(FImageCache.Objects[p]).Picture.Width, MaxW);
            Size.cy := TMdImageItem(FImageCache.Objects[p]).Picture.Height * Size.cx div TMdImageItem(FImageCache.Objects[p]).Picture.Width;
          end;
        end
        else
          LoadImageAsync(AImageUrl);
      end;
      
      if (CurrX + Size.cx > MaxW) and (CurrX > LineMargin) then
      begin
        FinishLine;
      end;
      SetLength(Line.Spans, Length(Line.Spans) + 1);
      Span.Text := AText;
      Span.Style := AStyle;
      Span.BaseStyle := ABaseStyle;
      Span.ImageUrl := AImageUrl;
      Span.SourceStart := ASourceStart;
      Span.SourceLen := ASourceLen;
      Span.FontColor := AColor;
      Span.Rect := Rect(CurrX, CurrY, CurrX + Size.cx, CurrY + Size.cy);
      Line.Spans[High(Line.Spans)] := Span;
      Line.MaxAscent := Max(Line.MaxAscent, Size.cy); // Images count as full ascent for now
      Line.MaxDescent := Max(Line.MaxDescent, 0);
      Line.Height := Max(Line.Height, Line.MaxAscent + Line.MaxDescent);
      CurrX := CurrX + Size.cx;
      Exit;
    end;

    // Table or CodeBlock: do not split by space
    if AStyle in [msTable, msCodeBlock, msHR] then
    begin
      if AStyle = msHR then RemainingText := ' ';
      Size := GetCachedTextExtent(RemainingText);
      if AStyle = msTable then
      begin
        Inc(Size.cx, 20);
        Inc(Size.cy, 12);
        Inc(SpanAscent, 6);
        Inc(SpanDescent, 6);
      end
      else if AStyle = msCodeBlock then
      begin
        Inc(Size.cx, 30); // More horizontal padding for code blocks
        Inc(Size.cy, 12);
        Inc(SpanAscent, 6);
        Inc(SpanDescent, 6);
      end;
      if (CurrX + Size.cx > MaxW) and (CurrX > LineMargin) then
      begin
        FinishLine;
      end;
      SetLength(Line.Spans, Length(Line.Spans) + 1);
      Span.Text := RemainingText;
      Span.Style := AStyle;
      Span.BaseStyle := ABaseStyle;
      Span.SourceStart := ASourceStart;
      Span.SourceLen := ASourceLen;
      Span.FontColor := AColor;
      Span.Rect := Rect(CurrX, CurrY, CurrX + Size.cx, CurrY + Size.cy);
      Line.Spans[High(Line.Spans)] := Span;
      Line.MaxAscent := Max(Line.MaxAscent, SpanAscent);
      Line.MaxDescent := Max(Line.MaxDescent, SpanDescent);
      Line.Height := Max(Line.Height, Line.MaxAscent + Line.MaxDescent);
      CurrX := CurrX + Size.cx;
      Exit;
    end;

    while RemainingText <> '' do
    begin
      p := Pos(' ', RemainingText);
      if p > 0 then
      begin
        Word := Copy(RemainingText, 1, p);
        Delete(RemainingText, 1, p);
      end
      else
      begin
        Word := RemainingText;
        RemainingText := '';
      end;
      
      Size := GetCachedTextExtent(Word);
      if AStyle = msCode then
      begin
        Inc(Size.cy, 4);
        Inc(SpanAscent, 2);
        Inc(SpanDescent, 2);
      end;
      if (CurrX + Size.cx > MaxW) and (CurrX > LineMargin) then
      begin
        FinishLine;
      end;
      
      SetLength(Line.Spans, Length(Line.Spans) + 1);
      Span.Text := Word;
      Span.Style := AStyle;
      Span.BaseStyle := ABaseStyle;
      Span.SourceStart := ASourceStart + (Length(AText) - Length(RemainingText) - Length(Word));
      Span.SourceLen := Length(Word);
      Span.FontColor := AColor;
      Span.Rect := Rect(CurrX, CurrY, CurrX + Size.cx, CurrY + Size.cy);
      Line.Spans[High(Line.Spans)] := Span;
      Line.MaxAscent := Max(Line.MaxAscent, SpanAscent);
      Line.MaxDescent := Max(Line.MaxDescent, SpanDescent);
      Line.Height := Max(Line.Height, Line.MaxAscent + Line.MaxDescent);
      CurrX := CurrX + Size.cx;
    end;
  end;

  procedure ProcessTableBlock(ABlock: TStringList; AStartPos: Integer);
  var
    RowIdx, ColIdx, SepRowIdx, HeaderRowIdx: Integer;
    RowText: string;
    ColWidths: array of Integer;
    MaxCols: Integer;
    CurrentLinePos: Integer;
    Cells: TStringList;
    IsHeaderRow: Boolean;
    TM: TLCLTextMetric;
    TotalW: Integer;
    MinColW: Integer;
    Ratio: Double;

    function IsSeparatorRow(const S: string): Boolean;
    var
      k: Integer;
      c: Char;
    begin
      Result := (Trim(S) <> '');
      if not Result then Exit;
      for k := 1 to Length(S) do
      begin
        c := S[k];
        if not (c in ['|', '-', ':', ' ']) then
        begin
          Result := False;
          Exit;
        end;
      end;
    end;

    procedure ParseTableCells(const Row: string; Dest: TStrings);
    var
      k: Integer;
      cell: string;
    begin
      Dest.Clear;
      cell := '';
      for k := 1 to Length(Row) do
      begin
        if Row[k] = '|' then
        begin
          Dest.Add(Trim(cell));
          cell := '';
        end
        else
          cell := cell + Row[k];
      end;
      Dest.Add(Trim(cell));

      if (Length(Row) > 0) and (Row[1] = '|') and (Dest.Count > 0) and (Dest[0] = '') then
        Dest.Delete(0);
      if (Length(Row) > 0) and (Row[Length(Row)] = '|') and (Dest.Count > 0) and (Dest[Dest.Count - 1] = '') then
        Dest.Delete(Dest.Count - 1);
    end;

    procedure ApplyTableFont(AHeader: Boolean);
    begin
      Canvas.Font.Name := 'Courier New';
      Canvas.Font.Size := Self.Font.Size;
      Canvas.Font.Style := Self.Font.Style;
      if AHeader then
        Canvas.Font.Style := Canvas.Font.Style + [fsBold];
      Canvas.Font.Color := Self.Font.Color;
    end;

    function MeasureCellWidth(const S: string; AHeader: Boolean): Integer;
    const
      PadX = 10;
    begin
      ApplyTableFont(AHeader);
      Result := Canvas.TextWidth(S) + PadX * 2;
    end;

    procedure AddTableCellSpan(ALeft, ATop, ARight, ABottom: Integer; const ACellText: string; ARowStartPos, ARowLen: Integer);
    var
      Span: TMdSpan;
    begin
      SetLength(Line.Spans, Length(Line.Spans) + 1);
      Span.Text := ACellText;
      Span.Style := msTable;
      Span.BaseStyle := msNormal;
      Span.ImageUrl := '';
      Span.SourceStart := ARowStartPos;
      Span.SourceLen := ARowLen;
      Span.Rect := Rect(ALeft, ATop, ARight, ABottom);
      Line.Spans[High(Line.Spans)] := Span;
    end;
  begin
    if (Canvas = nil) or (ABlock.Count = 0) then Exit;

    Cells := TStringList.Create;
    try
      SepRowIdx := -1;
      for RowIdx := 0 to ABlock.Count - 1 do
      begin
        if IsSeparatorRow(ABlock[RowIdx]) then
        begin
          SepRowIdx := RowIdx;
          Break;
        end;
      end;
      if SepRowIdx > 0 then
        HeaderRowIdx := SepRowIdx - 1
      else
        HeaderRowIdx := -1;

      MaxCols := 0;
      SetLength(ColWidths, 0);
      for RowIdx := 0 to ABlock.Count - 1 do
      begin
        RowText := ABlock[RowIdx];
        if IsSeparatorRow(RowText) then Continue;
        ParseTableCells(RowText, Cells);
        MaxCols := Max(MaxCols, Cells.Count);
      end;
      if MaxCols = 0 then Exit;

      SetLength(ColWidths, MaxCols);
      for ColIdx := 0 to MaxCols - 1 do
        ColWidths[ColIdx] := 30;

      for RowIdx := 0 to ABlock.Count - 1 do
      begin
        RowText := ABlock[RowIdx];
        if IsSeparatorRow(RowText) then Continue;
        IsHeaderRow := (RowIdx = HeaderRowIdx);
        ParseTableCells(RowText, Cells);
        while Cells.Count < MaxCols do Cells.Add('');
        for ColIdx := 0 to MaxCols - 1 do
          ColWidths[ColIdx] := Max(ColWidths[ColIdx], MeasureCellWidth(Cells[ColIdx], IsHeaderRow));
      end;

      if MaxCols > 0 then
      begin
        TotalW := 0;
        for ColIdx := 0 to MaxCols - 1 do Inc(TotalW, ColWidths[ColIdx]);
        if TotalW > MaxW then
        begin
          MinColW := 30;
          Ratio := MaxW / TotalW;
          TotalW := 0;
          for ColIdx := 0 to MaxCols - 1 do
          begin
            ColWidths[ColIdx] := Max(MinColW, Round(ColWidths[ColIdx] * Ratio));
            Inc(TotalW, ColWidths[ColIdx]);
          end;
          if TotalW > MaxW then
            ColWidths[MaxCols - 1] := Max(MinColW, ColWidths[MaxCols - 1] - (TotalW - MaxW))
          else if TotalW < MaxW then
            ColWidths[MaxCols - 1] := ColWidths[MaxCols - 1] + (MaxW - TotalW);
        end;
      end;

      CurrentLinePos := AStartPos;
      for RowIdx := 0 to ABlock.Count - 1 do
      begin
        RowText := ABlock[RowIdx];
        if IsSeparatorRow(RowText) then
        begin
          CurrentLinePos := CurrentLinePos + Length(RowText) + 2;
          Continue;
        end;

        IsHeaderRow := (RowIdx = HeaderRowIdx);
        ParseTableCells(RowText, Cells);
        while Cells.Count < MaxCols do Cells.Add('');

        Line.IsTableHeader := IsHeaderRow;
        ApplyTableFont(IsHeaderRow);
        Canvas.GetTextMetrics(TM);
        Line.MaxAscent := (TM.Height - TM.Descender) + 6;
        if TM.Descender < 0 then
          Line.MaxDescent := -TM.Descender + 6
        else
          Line.MaxDescent := TM.Descender + 6;
        Line.Height := Line.MaxAscent + Line.MaxDescent;

        CurrX := 10;
        for ColIdx := 0 to MaxCols - 1 do
        begin
          AddTableCellSpan(CurrX, CurrY, CurrX + ColWidths[ColIdx], CurrY + Line.Height, Cells[ColIdx], CurrentLinePos, Length(RowText));
          CurrX := CurrX + ColWidths[ColIdx];
        end;

        FinishLine;
        CurrentLinePos := CurrentLinePos + Length(RowText) + 2;
      end;
    finally
      Cells.Free;
    end;
  end;

  procedure ParseLine(S: string; ALineOffset: Integer);
  var
    Style, Style2: TMdStyle;
    p, lastP: Integer;
    imgAlt, imgUrl: string;
    p2, p3, p4: Integer;
    delim: string;
    delimChar: Char;
    Color2: TColor;
  begin
    Style := msNormal;
    if (Length(S) >= 3) and (Copy(S, 1, 3) = '```') then
    begin
       Exit; 
    end;

    if Copy(S, 1, 3) = '###' then begin Style := msHeader3; Delete(S, 1, 3); end
    else if Copy(S, 1, 2) = '##' then begin Style := msHeader2; Delete(S, 1, 2); end
    else if Copy(S, 1, 1) = '#' then begin Style := msHeader1; Delete(S, 1, 1); end
    else if (Length(S) > 0) and (S[1] = '>') then begin Style := msQuote; Delete(S, 1, 1); LineMargin := 30; CurrX := 30; end
    else if (Length(S) >= 3) and (Copy(S, 1, 3) = '---') then begin Style := msHR; end
    else if (Length(S) >= 2) and ((Copy(S, 1, 2) = '- ') or (Copy(S, 1, 2) = '* ')) then begin Style := msList; Delete(S, 1, 2); LineMargin := 30; CurrX := 30; end;

    if (Style = msNormal) and (Copy(S, 1, 4) = '####') then begin Style := msHeader3; Delete(S, 1, 4); end;
    
    if not (Style in [msTable, msList]) then
      S := TrimLeft(S);
    
    lastP := 1;
    p := 1;
    while p <= Length(S) do
    begin
      // Link [text](url)
      if (S[p] = '[') then
      begin
        p2 := 0;
        for p3 := p + 1 to Length(S) do if S[p3] = ']' then begin p2 := p3; break; end;
        if (p2 > 0) and (p2 < Length(S)) and (S[p2+1] = '(') then
        begin
          p4 := 0;
          for p3 := p2 + 2 to Length(S) do if S[p3] = ')' then begin p4 := p3; break; end;
          if p4 > 0 then
          begin
            if p > lastP then AddSpan(Copy(S, lastP, p - lastP), Style, ALineOffset + lastP - 1, p - lastP);
            AddSpan(Copy(S, p + 1, p2 - (p + 1)), msLink, ALineOffset + p, p2 - (p + 1), Copy(S, p2 + 2, p4 - (p2 + 2)), Style);
            p := p4 + 1; lastP := p; Continue;
          end;
        end;
      end;

      if (S[p] = '!') and (p < Length(S)) and (S[p+1] = '[') then
      begin
        p2 := 0;
        for p3 := p + 2 to Length(S) do if S[p3] = ']' then begin p2 := p3; break; end;
        if (p2 > 0) and (p2 < Length(S)) and (S[p2 + 1] = '(') then
        begin
          p4 := 0;
          for p3 := p2 + 2 to Length(S) do if S[p3] = ')' then begin p4 := p3; break; end;
          if p4 > 0 then
          begin
            if p > lastP then AddSpan(Copy(S, lastP, p - lastP), Style, ALineOffset + lastP - 1, p - lastP);
            imgAlt := Copy(S, p + 2, p2 - (p + 2));
            imgUrl := Copy(S, p2 + 2, p4 - (p2 + 2));
            AddSpan('[图片: ' + imgAlt + ']', msImage, ALineOffset + p - 1, p4 - p + 1, imgUrl, Style);
            p := p4 + 1; lastP := p; Continue;
          end;
        end;
      end;
      
      if (p <= Length(S)) and ((Copy(S, p, 2) = '**') or (Copy(S, p, 2) = '__')) then
      begin
        delim := Copy(S, p, 2);
        if p > lastP then AddSpan(Copy(S, lastP, p - lastP), Style, ALineOffset + lastP - 1, p - lastP);
        Inc(p, 2); lastP := p;
        while (p <= Length(S)) and (Copy(S, p, 2) <> delim) do Inc(p);
        AddSpan(Copy(S, lastP, p - lastP), msBold, ALineOffset + lastP - 1, p - lastP, '', Style);
        if p <= Length(S) then Inc(p, 2);
        lastP := p;
      end
      else if (p <= Length(S)) and ((S[p] = '*') or (S[p] = '_')) then
      begin
        delimChar := S[p];
        if p > lastP then AddSpan(Copy(S, lastP, p - lastP), Style, ALineOffset + lastP - 1, p - lastP);
        Inc(p); lastP := p;
        while (p <= Length(S)) and (S[p] <> delimChar) do Inc(p);
        AddSpan(Copy(S, lastP, p - lastP), msItalic, ALineOffset + lastP - 1, p - lastP, '', Style);
        if p <= Length(S) then Inc(p);
        lastP := p;
      end
      else if (p <= Length(S)) and (S[p] = '`') then
      begin
        if p > lastP then AddSpan(Copy(S, lastP, p - lastP), Style, ALineOffset + lastP - 1, p - lastP);
        Inc(p); lastP := p;
        while (p <= Length(S)) and (S[p] <> '`') do Inc(p);
        AddSpan(Copy(S, lastP, p - lastP), msCode, ALineOffset + lastP - 1, p - lastP, '', Style);
        if p <= Length(S) then Inc(p);
        lastP := p;
      end
      else if (p <= Length(S)) and (S[p] = '<') then
      begin
        p2 := 0;
        for p3 := p + 1 to Length(S) do if S[p3] = '>' then begin p2 := p3; break; end;
        if p2 > 0 then
        begin
          delim := LowerCase(Copy(S, p + 1, p2 - (p + 1)));
          // Self-closing tags
          if (delim = 'br') or (delim = 'br/') then
          begin
            if p > lastP then AddSpan(Copy(S, lastP, p - lastP), Style, ALineOffset + lastP - 1, p - lastP);
            FinishLine;
            p := p2 + 1; lastP := p; Continue;
          end;
          
          // Image tag <img src="...">
          if Pos('img ', delim) = 1 then
          begin
            p3 := Pos('src="', delim);
            if p3 > 0 then
            begin
               p4 := Pos('"', Copy(delim, p3 + 5, MaxInt));
               if p4 > 0 then
               begin
                 imgUrl := Copy(delim, p3 + 5, p4 - 1);
                 if p > lastP then AddSpan(Copy(S, lastP, p - lastP), Style, ALineOffset + lastP - 1, p - lastP);
                 AddSpan('[图片]', msImage, ALineOffset + p - 1, p2 - p + 1, imgUrl, Style);
                 p := p2 + 1; lastP := p; Continue;
               end;
            end;
          end;

          // Tags with closing tags
          p3 := 0;
          if (delim = 'u') or (delim = 'del') or (delim = 's') or (delim = 'strike') or 
             (delim = 'sub') or (delim = 'sup') or (delim = 'b') or (delim = 'strong') or
             (delim = 'i') or (delim = 'em') or (Pos('font', delim) = 1) then
          begin
            // Find closing tag
            if Pos('font', delim) = 1 then
              delimChar := 'f' // Use 'f' as marker for font
            else
              delimChar := delim[1];
            
            p4 := 0;
            if delim = 'u' then delim := '</u>'
            else if delim = 'del' then delim := '</del>'
            else if delim = 's' then delim := '</s>'
            else if delim = 'strike' then delim := '</strike>'
            else if delim = 'sub' then delim := '</sub>'
            else if delim = 'sup' then delim := '</sup>'
            else if (delim = 'b') or (delim = 'strong') then delim := '</strong>' // Placeholder, will match both </b> and </strong> if we use delim variable carefully
            else if (delim = 'i') or (delim = 'em') then delim := '</em>' // Placeholder
            else if Pos('font', delim) = 1 then delim := '</font>';

            // Refine the closing tag for b/strong and i/em
            if (Copy(S, p + 1, p2 - (p + 1)) = 'b') then delim := '</b>'
            else if (Copy(S, p + 1, p2 - (p + 1)) = 'strong') then delim := '</strong>'
            else if (Copy(S, p + 1, p2 - (p + 1)) = 'i') then delim := '</i>'
            else if (Copy(S, p + 1, p2 - (p + 1)) = 'em') then delim := '</em>';
            
            if delim <> '' then
            begin
              p4 := Pos(delim, LowerCase(Copy(S, p2 + 1, MaxInt)));
              if p4 > 0 then
              begin
                p4 := p2 + p4; // Position of </tag>
                if p > lastP then AddSpan(Copy(S, lastP, p - lastP), Style, ALineOffset + lastP - 1, p - lastP);
                
                // Determine style and color
                Style2 := msNormal;
                Color2 := clNone;
                if delim = '</u>' then Style2 := msUnderline
                else if (delim = '</del>') or (delim = '</s>') or (delim = '</strike>') then Style2 := msStrike
                else if delim = '</sub>' then Style2 := msSub
                else if delim = '</sup>' then Style2 := msSup
                else if (delim = '</b>') or (delim = '</strong>') then Style2 := msBold
                else if (delim = '</i>') or (delim = '</em>') then Style2 := msItalic
                else if delim = '</font>' then
                begin
                   // Extract color
                   p3 := Pos('color=', LowerCase(Copy(S, p + 1, p2 - (p + 1))));
                   if p3 > 0 then
                   begin
                      imgAlt := Copy(S, p + p3 + 6, MaxInt);
                      if (imgAlt <> '') and (imgAlt[1] = '"') then
                      begin
                        Delete(imgAlt, 1, 1);
                        p3 := Pos('"', imgAlt);
                        if p3 > 0 then
                          Color2 := HtmlColorToTColor(Copy(imgAlt, 1, p3 - 1));
                      end
                      else
                      begin
                        p3 := Pos(' ', imgAlt);
                        if (p3 = 0) or (p3 > Pos('>', imgAlt)) then p3 := Pos('>', imgAlt); 
                        if p3 > 0 then
                          Color2 := HtmlColorToTColor(Copy(imgAlt, 1, p3 - 1))
                        else
                          Color2 := HtmlColorToTColor(imgAlt); // Case like <font color=red>
                      end;
                   end;
                end;
                
                AddSpan(Copy(S, p2 + 1, p4 - (p2 + 1)), Style2, ALineOffset + p2, p4 - (p2 + 1), '', Style, Color2);
                p := p4 + Length(delim); lastP := p; Continue;
              end;
            end;
          end;
        end;
        Inc(p);
      end
      else Inc(p);
    end;
    
    if lastP <= Length(S) then
      AddSpan(Copy(S, lastP, MaxInt), Style, ALineOffset + lastP - 1, Length(S) - lastP + 1);
    
    FinishLine;
  end;

var
  TableBlock: TStringList;
  i, j, k, LineStartPos: Integer;
  InCodeBlock: Boolean;
  S: string;
begin
  if FUpdating or not HandleAllocated then Exit;
  FUpdating := True;
  try
      ClearLines;
      if (Canvas = nil) then Exit;
      
      // Always reserve space for scrollbar to avoid layout jitter when it appears
      MaxW := Max(100, ClientWidth - 20 - FVScrollBar.Width); 
      
      CurrX := 10;
    CurrY := 10;
    LineMargin := 10;
    Line := TMdLine.Create;
    Line.Top := CurrY;
    InCodeBlock := False;
    LineStartPos := 1;
    
    FLayoutStringList.Text := FText;
    i := 0;
    while i < FLayoutStringList.Count do
    begin
      if (Length(FLayoutStringList[i]) >= 3) and (Copy(FLayoutStringList[i], 1, 3) = '```') then
      begin
        InCodeBlock := not InCodeBlock;
        LineStartPos := LineStartPos + Length(FLayoutStringList[i]) + 2;
        Inc(i);
        Continue;
      end;
      
      if InCodeBlock then
      begin
        LineMargin := 10;
        CurrX := 10;
        AddSpan(FLayoutStringList[i], msCodeBlock, LineStartPos, Length(FLayoutStringList[i]));
        
        // Determine code block part
        if (i > 0) and (Length(FLayoutStringList[i-1]) >= 3) and (Copy(FLayoutStringList[i-1], 1, 3) = '```') then
        begin
           if (i < FLayoutStringList.Count - 1) and (Length(FLayoutStringList[i+1]) >= 3) and (Copy(FLayoutStringList[i+1], 1, 3) = '```') then
             Line.CodeBlockPart := cbSingle
           else
             Line.CodeBlockPart := cbFirst;
        end
        else if (i < FLayoutStringList.Count - 1) and (Length(FLayoutStringList[i+1]) >= 3) and (Copy(FLayoutStringList[i+1], 1, 3) = '```') then
           Line.CodeBlockPart := cbLast
        else
           Line.CodeBlockPart := cbMiddle;

        FinishLine;
        LineStartPos := LineStartPos + Length(FLayoutStringList[i]) + 2;
        Inc(i);
      end
      else
      begin
        // Check for table block
        if (Length(FLayoutStringList[i]) > 0) and (FLayoutStringList[i][1] = '|') then
        begin
          LineMargin := 10;
          CurrX := 10;
          // Gather table rows
          j := i;
          while (j < FLayoutStringList.Count) and (Length(FLayoutStringList[j]) > 0) and (FLayoutStringList[j][1] = '|') do
            Inc(j);
          
          // Process gathered table rows
           begin
             TableBlock := TStringList.Create;
             try
               for k := i to j - 1 do TableBlock.Add(FLayoutStringList[k]);
               ProcessTableBlock(TableBlock, LineStartPos);
             finally
               TableBlock.Free;
             end;
             // Update LineStartPos based on processed lines
             for k := i to j - 1 do
               LineStartPos := LineStartPos + Length(FLayoutStringList[k]) + 2;
             i := j;
           end;
        end
        else
        begin
          LineMargin := 10;
          CurrX := 10;
          
          // Check for alignment tags at the beginning of the line
          S := FLayoutStringList[i];
          if Pos('<p align="center">', LowerCase(S)) = 1 then
          begin
            Line.Alignment := taCenter;
            Delete(S, 1, 18);
          end
          else if Pos('<p align="right">', LowerCase(S)) = 1 then
          begin
            Line.Alignment := taRightJustify;
            Delete(S, 1, 17);
          end
          else if Pos('<center>', LowerCase(S)) = 1 then
          begin
            Line.Alignment := taCenter;
            Delete(S, 1, 8);
          end;
          
          ParseLine(S, LineStartPos);
          LineStartPos := LineStartPos + Length(FLayoutStringList[i]) + 2;
          Inc(i);
        end;
      end;
    end;
    
    FinishLine;
      
    FContentHeight := CurrY + 20;
    
    FVScrollBar.Max := Max(0, FContentHeight - ClientHeight);
    FVScrollBar.PageSize := ClientHeight;
    FVScrollBar.Visible := FContentHeight > ClientHeight;
    
    Invalidate;
  finally
    FUpdating := False;
  end;
end;

type
  TImageThread = class(TThread)
  private
    FUrl: string;
    FView: TMdView;
    procedure DoSync;
  protected
    procedure Execute; override;
  public
    constructor Create(AView: TMdView; const AUrl: string);
  end;

constructor TImageThread.Create(AView: TMdView; const AUrl: string);
begin
  inherited Create(False);
  FreeOnTerminate := True;
  FView := AView;
  FUrl := AUrl;
end;

procedure TImageThread.DoSync;
var
  LocalItem: TMdImageItem;
  p: Integer;
begin
  p := FView.FImageCache.IndexOf(FUrl);
  if p >= 0 then
  begin
    LocalItem := TMdImageItem(FView.FImageCache.Objects[p]);
    LocalItem.Loading := False;
    FView.UpdateLayout;
    FView.Invalidate;
  end;
end;

procedure TImageThread.Execute;
var
  Client: TFPHTTPClient;
  MS: TMemoryStream;
  LocalItem: TMdImageItem;
  p: Integer;
begin
  MS := TMemoryStream.Create;
  Client := TFPHTTPClient.Create(nil);
  try
    try
      if Pos('http', FUrl) = 1 then
      begin
        Client.AllowRedirect := True;
        Client.Get(FUrl, MS);
      end
      else if FileExists(FUrl) then
        MS.LoadFromFile(FUrl);
        
      if MS.Size > 0 then
      begin
        MS.Position := 0;
        // Synchronize can only use procedures, not anonymous methods in some FPC versions
        p := FView.FImageCache.IndexOf(FUrl);
        if p >= 0 then
        begin
          LocalItem := TMdImageItem(FView.FImageCache.Objects[p]);
          try
            LocalItem.Picture.LoadFromStream(MS);
            Synchronize(@DoSync);
          except
            // Ignore load errors
          end;
        end;
      end;
    except
      // Handle download/load error
    end;
  finally
    Client.Free;
    MS.Free;
  end;
end;

procedure TMdView.LoadImageAsync(const AUrl: string);
var
  Item: TMdImageItem;
begin
  if FImageCache.IndexOf(AUrl) >= 0 then Exit;
  
  Item := TMdImageItem.Create;
  Item.Loading := True;
  FImageCache.AddObject(AUrl, Item);
  
  TImageThread.Create(Self, AUrl);
end;

function TMdView.HtmlColorToTColor(const AHtmColor: string): TColor;
var
  s: string;
begin
  Result := clBlack;
  s := LowerCase(Trim(AHtmColor));
  if s = '' then Exit;
  if s[1] = '#' then
  begin
    Delete(s, 1, 1);
    if Length(s) = 6 then
      Result := RGBToColor(
        StrToIntDef('$' + Copy(s, 1, 2), 0),
        StrToIntDef('$' + Copy(s, 3, 2), 0),
        StrToIntDef('$' + Copy(s, 5, 2), 0)
      )
    else if Length(s) = 3 then
      Result := RGBToColor(
        StrToIntDef('$' + s[1] + s[1], 0),
        StrToIntDef('$' + s[2] + s[2], 0),
        StrToIntDef('$' + s[3] + s[3], 0)
      );
  end
  else
  begin
    if s = 'red' then Result := clRed
    else if s = 'blue' then Result := clBlue
    else if s = 'green' then Result := clGreen
    else if s = 'yellow' then Result := clYellow
    else if s = 'gray' then Result := clGray
    else if s = 'white' then Result := clWhite
    else if s = 'black' then Result := clBlack;
  end;
end;

function TMdView.GetScaledFontSize(ASize: Integer): Integer;
begin
  // Inspired by the technical report: convert points to pixels based on Screen PPI
  // Use 72.0 as the base for points (pt).
  Result := Round(ASize * (Screen.PixelsPerInch / 72.0));
end;

procedure TMdView.CopySelection;
var
  SelText: string;
  L, S, C: Integer;
  StartL, EndL, StartS, EndS, StartC, EndC: Integer;
  Line: TMdLine;
  Span: TMdSpan;
  MinPos, MaxPos: Integer;
begin
  if (FSelectionStartLine < 0) or (FSelectionEndLine < 0) then Exit;
  
  // Normalize selection
  if (FSelectionStartLine < FSelectionEndLine) or 
     ((FSelectionStartLine = FSelectionEndLine) and (FSelectionStartSpan < FSelectionEndSpan)) or
     ((FSelectionStartLine = FSelectionEndLine) and (FSelectionStartSpan = FSelectionEndSpan) and (FSelectionStartChar <= FSelectionEndChar)) then
  begin
    StartL := FSelectionStartLine; StartS := FSelectionStartSpan; StartC := FSelectionStartChar;
    EndL := FSelectionEndLine; EndS := FSelectionEndSpan; EndC := FSelectionEndChar;
  end
  else
  begin
    StartL := FSelectionEndLine; StartS := FSelectionEndSpan; StartC := FSelectionEndChar;
    EndL := FSelectionStartLine; EndS := FSelectionStartSpan; EndC := FSelectionStartChar;
  end;

  MinPos := MaxInt;
  MaxPos := -1;

  for L := StartL to EndL do
  begin
    Line := TMdLine(FLines[L]);
    for S := 0 to High(Line.Spans) do
    begin
      if (L = StartL) and (S < StartS) then Continue;
      if (L = EndL) and (S > EndS) then Continue;
      
      Span := Line.Spans[S];
      if Span.SourceStart < MinPos then MinPos := Span.SourceStart;
      if Span.SourceStart + Span.SourceLen > MaxPos then MaxPos := Span.SourceStart + Span.SourceLen;
    end;
  end;

  if (MinPos < MaxInt) and (MaxPos > 0) then
  begin
    SelText := Copy(FText, MinPos, MaxPos - MinPos + 1);
    Clipboard.AsText := SelText;
  end;
end;

procedure TMdView.MouseDown(Button: TMouseButton; Shift: TShiftState; X, Y: Integer);
var
  L, S, C: Integer;
  Line: TMdLine;
  Span: TMdSpan;
  OffY: Integer;
begin
  inherited MouseDown(Button, Shift, X, Y);
  if Button = mbLeft then
  begin
    FSelecting := True;
    OffY := FVScrollBar.Position;
    FSelectionStartLine := -1;
    
    for L := 0 to FLines.Count - 1 do
    begin
      Line := TMdLine(FLines[L]);
      for S := 0 to High(Line.Spans) do
      begin
        Span := Line.Spans[S];
        if PtInRect(Rect(Span.Rect.Left, Span.Rect.Top - OffY, Span.Rect.Right, Span.Rect.Bottom - OffY), Point(X, Y)) then
        begin
          FSelectionStartLine := L;
          FSelectionStartSpan := S;
          FSelectionStartChar := 1; // Simplified
          FSelectionEndLine := L;
          FSelectionEndSpan := S;
          FSelectionEndChar := Length(Span.Text);
          Invalidate;
          Exit;
        end;
      end;
    end;
    FSelectionStartLine := -1;
    FSelectionEndLine := -1;
    Invalidate;
  end;
end;

procedure TMdView.MouseMove(Shift: TShiftState; X, Y: Integer);
var
  L, S: Integer;
  Line: TMdLine;
  Span: TMdSpan;
  OffY: Integer;
  FoundLink: Boolean;
begin
  inherited MouseMove(Shift, X, Y);
  OffY := FVScrollBar.Position;
  FoundLink := False;
  
  if FSelecting then
  begin
    for L := 0 to FLines.Count - 1 do
    begin
      Line := TMdLine(FLines[L]);
      for S := 0 to High(Line.Spans) do
      begin
        Span := Line.Spans[S];
        if PtInRect(Rect(Span.Rect.Left, Span.Rect.Top - OffY, Span.Rect.Right, Span.Rect.Bottom - OffY), Point(X, Y)) then
        begin
          FSelectionEndLine := L;
          FSelectionEndSpan := S;
          FSelectionEndChar := Length(Span.Text);
          Invalidate;
          Exit;
        end;
      end;
    end;
  end
  else
  begin
    // Check for link cursor
    for L := 0 to FLines.Count - 1 do
    begin
      Line := TMdLine(FLines[L]);
      for S := 0 to High(Line.Spans) do
      begin
        Span := Line.Spans[S];
        if (Span.Style = msLink) and PtInRect(Rect(Span.Rect.Left, Span.Rect.Top - OffY, Span.Rect.Right, Span.Rect.Bottom - OffY), Point(X, Y)) then
        begin
          FoundLink := True;
          break;
        end;
      end;
      if FoundLink then break;
    end;
    if FoundLink then Cursor := crHandPoint else Cursor := crDefault;
  end;
end;

procedure TMdView.MouseUp(Button: TMouseButton; Shift: TShiftState; X, Y: Integer);
var
  L, S: Integer;
  Line: TMdLine;
  Span: TMdSpan;
  OffY: Integer;
begin
  inherited MouseUp(Button, Shift, X, Y);
  if (Button = mbLeft) and not FSelecting then
  begin
    OffY := FVScrollBar.Position;
    for L := 0 to FLines.Count - 1 do
    begin
      Line := TMdLine(FLines[L]);
      for S := 0 to High(Line.Spans) do
      begin
        Span := Line.Spans[S];
        if (Span.Style = msLink) and (Span.ImageUrl <> '') and 
           PtInRect(Rect(Span.Rect.Left, Span.Rect.Top - OffY, Span.Rect.Right, Span.Rect.Bottom - OffY), Point(X, Y)) then
        begin
          OpenURL(Span.ImageUrl);
          Exit;
        end;
      end;
    end;
  end;
  FSelecting := False;
end;

procedure TMdView.KeyDown(var Key: Word; Shift: TShiftState);
begin
  if (Key = VK_C) and (ssCtrl in Shift) then
  begin
    CopySelection;
    Key := 0;
  end;
  inherited KeyDown(Key, Shift);
end;

procedure TMdView.Paint;
var
  i, j: Integer;
  Line: TMdLine;
  Span: TMdSpan;
  OffY: Integer;
  ImgItem: TMdImageItem;
  p: Integer;
  InSelection: Boolean;
  StartL, EndL, StartS, EndS: Integer;
  TM: TLCLTextMetric;
  RowLeft, RowRight, RowTop, RowBottom: Integer;
  BaselineY, CharAscent: Integer;
begin
  Canvas.Brush.Color := Color;
  Canvas.FillRect(ClientRect);
  
  OffY := FVScrollBar.Position;
  
  // Normalize selection for painting
  if (FSelectionStartLine >= 0) and (FSelectionEndLine >= 0) then
  begin
    if (FSelectionStartLine < FSelectionEndLine) or 
       ((FSelectionStartLine = FSelectionEndLine) and (FSelectionStartSpan <= FSelectionEndSpan)) then
    begin
      StartL := FSelectionStartLine; StartS := FSelectionStartSpan;
      EndL := FSelectionEndLine; EndS := FSelectionEndSpan;
    end
    else
    begin
      StartL := FSelectionEndLine; StartS := FSelectionEndSpan;
      EndL := FSelectionStartLine; EndS := FSelectionStartSpan;
    end;
  end
  else
  begin
    StartL := -1; EndL := -1;
  end;

  for i := 0 to FLines.Count - 1 do
  begin
    Line := TMdLine(FLines[i]);

    if (Length(Line.Spans) > 0) and (Line.Spans[0].Style = msTable) then
    begin
      if (Line.Spans[0].Rect.Bottom - OffY >= 0) and (Line.Spans[0].Rect.Top - OffY <= ClientHeight) then
      begin
        Canvas.Font.Name := 'Courier New';
        Canvas.Font.Size := Self.Font.Size;
        Canvas.Font.Style := Self.Font.Style;
        if Line.IsTableHeader then
          Canvas.Font.Style := Canvas.Font.Style + [fsBold];
        Canvas.Font.Color := clBlack;

        Canvas.Brush.Style := bsSolid;
        if Line.IsTableHeader then
          Canvas.Brush.Color := $00E0E0E0
        else
          Canvas.Brush.Color := $00F9F9F9;

        for j := 0 to High(Line.Spans) do
        begin
          Span := Line.Spans[j];
          Canvas.FillRect(Rect(Span.Rect.Left, Span.Rect.Top - OffY, Span.Rect.Right, Span.Rect.Top + Line.Height + Round(Line.Height * 0.3) - OffY));

          if (StartL >= 0) then
          begin
            InSelection := False;
            if (i > StartL) and (i < EndL) then InSelection := True
            else if (i = StartL) and (i = EndL) then InSelection := (j >= StartS) and (j <= EndS)
            else if (i = StartL) then InSelection := (j >= StartS)
            else if (i = EndL) then InSelection := (j <= EndS);

            if InSelection then
            begin
              Canvas.Brush.Color := clHighlight;
              Canvas.Font.Color := clHighlightText;
              Canvas.FillRect(Rect(Span.Rect.Left, Span.Rect.Top - OffY, Span.Rect.Right, Span.Rect.Top + Line.Height + Round(Line.Height * 0.3) - OffY));
              if Line.IsTableHeader then
                Canvas.Brush.Color := $00E0E0E0
              else
                Canvas.Brush.Color := $00F9F9F9;
            end;
          end;
        end;

        Canvas.Pen.Color := $00C0C0C0;
        Canvas.Pen.Style := psSolid;
        Canvas.Pen.Width := 1;

        if Length(Line.Spans) > 0 then
        begin
          RowLeft := Line.Spans[0].Rect.Left;
          RowRight := Line.Spans[High(Line.Spans)].Rect.Right;
          RowTop := Line.Spans[0].Rect.Top - OffY;
          RowBottom := Line.Spans[0].Rect.Top + Line.Height + Round(Line.Height * 0.3) - OffY;

          Canvas.MoveTo(RowLeft, RowTop);
          Canvas.LineTo(RowRight, RowTop);
          Canvas.MoveTo(RowLeft, RowBottom);
          Canvas.LineTo(RowRight, RowBottom);

          Canvas.MoveTo(RowLeft, RowTop);
          Canvas.LineTo(RowLeft, RowBottom);
          for j := 0 to High(Line.Spans) do
          begin
            Canvas.MoveTo(Line.Spans[j].Rect.Right, RowTop);
            Canvas.LineTo(Line.Spans[j].Rect.Right, RowBottom);
          end;
        end;

        Canvas.Brush.Style := bsClear;
        Canvas.GetTextMetrics(TM);
        for j := 0 to High(Line.Spans) do
        begin
          Span := Line.Spans[j];
          Canvas.TextRect(
            Rect(Span.Rect.Left + 10, Span.Rect.Top - OffY, Span.Rect.Right - 10, Span.Rect.Top + Line.Height + Round(Line.Height * 0.3) - OffY),
            Span.Rect.Left + 10,
            Line.Top + Line.MaxAscent - (TM.Height - TM.Descender) - OffY,
            Span.Text
          );
        end;
      end;
      Continue;
    end;

    // Pass 1: Draw Backgrounds and Selection
    for j := 0 to High(Line.Spans) do
    begin
      Span := Line.Spans[j];
      if (Span.Rect.Bottom - OffY < 0) or (Span.Rect.Top - OffY > ClientHeight) then
        Continue;

      Canvas.Brush.Style := bsSolid;
      Canvas.Brush.Color := Color;
      Canvas.Pen.Style := psSolid;
      Canvas.Pen.Color := clSilver;

      case Span.Style of
        msCode: begin
          Canvas.Brush.Color := $00F0F0F0;
          Canvas.Pen.Color := $00E0E0E0;
          Canvas.RoundRect(Span.Rect.Left, Span.Rect.Top - OffY + 1, Span.Rect.Right, Span.Rect.Top + Line.Height - OffY - 1, 3, 3);
        end;
        msCodeBlock: begin
          Canvas.Brush.Color := $00F8F8F8; // Lighter, cleaner background
          Canvas.Pen.Color := $00D0D0D0;   // Slightly darker border for definition
          RowTop := Span.Rect.Top - OffY;
          RowBottom := Span.Rect.Top + Line.Height + Round(Line.Height * 0.3) - OffY;
          RowRight := ClientWidth - FVScrollBar.Width - 10;
          case Line.CodeBlockPart of
            cbFirst: begin
              Canvas.RoundRect(Span.Rect.Left, RowTop, RowRight, RowBottom + 10, 5, 5);
              Canvas.Pen.Style := psClear;
              Canvas.Rectangle(Span.Rect.Left + 1, RowBottom - 1, RowRight - 1, RowBottom + 1); 
              Canvas.Pen.Style := psSolid;
              Canvas.MoveTo(Span.Rect.Left, RowBottom - 1); Canvas.LineTo(Span.Rect.Left, RowBottom + 1);
              Canvas.MoveTo(RowRight, RowBottom - 1); Canvas.LineTo(RowRight, RowBottom + 1);
              // Left accent bar
              Canvas.Pen.Color := $00808080;
              Canvas.MoveTo(Span.Rect.Left + 2, RowTop + 5); Canvas.LineTo(Span.Rect.Left + 2, RowBottom + 1);
            end;
            cbMiddle: begin
              Canvas.FillRect(Rect(Span.Rect.Left, RowTop, RowRight, RowBottom + 1));
              Canvas.MoveTo(Span.Rect.Left, RowTop - 1); Canvas.LineTo(Span.Rect.Left, RowBottom + 1);
              Canvas.MoveTo(RowRight, RowTop - 1); Canvas.LineTo(RowRight, RowBottom + 1);
              // Left accent bar
              Canvas.Pen.Color := $00808080;
              Canvas.MoveTo(Span.Rect.Left + 2, RowTop - 1); Canvas.LineTo(Span.Rect.Left + 2, RowBottom + 1);
            end;
            cbLast: begin
              Canvas.RoundRect(Span.Rect.Left, RowTop - 10, RowRight, RowBottom, 5, 5);
              Canvas.Pen.Style := psClear;
              Canvas.Rectangle(Span.Rect.Left + 1, RowTop - 1, RowRight - 1, RowTop + 1); 
              Canvas.Pen.Style := psSolid;
              Canvas.MoveTo(Span.Rect.Left, RowTop - 1); Canvas.LineTo(Span.Rect.Left, RowTop + 1);
              Canvas.MoveTo(RowRight, RowTop - 1); Canvas.LineTo(RowRight, RowTop + 1);
              // Left accent bar
              Canvas.Pen.Color := $00808080;
              Canvas.MoveTo(Span.Rect.Left + 2, RowTop - 1); Canvas.LineTo(Span.Rect.Left + 2, RowBottom - 5);
            end;
            cbSingle: begin
              Canvas.RoundRect(Span.Rect.Left, RowTop, RowRight, RowBottom, 5, 5);
              // Left accent bar
              Canvas.Pen.Color := $00808080;
              Canvas.MoveTo(Span.Rect.Left + 2, RowTop + 5); Canvas.LineTo(Span.Rect.Left + 2, RowBottom - 5);
            end;
            else begin
              Canvas.FillRect(Rect(Span.Rect.Left, RowTop, RowRight, RowBottom));
            end;
          end;
        end;
        msQuote: begin
          Canvas.Brush.Color := $00D0D0D0;
          Canvas.FillRect(Rect(Span.Rect.Left - 15, Span.Rect.Top - OffY, Span.Rect.Left - 10, Span.Rect.Top + Line.Height + Round(Line.Height * 0.3) - OffY));
        end;
      end;

      // Selection Highlight
      if (StartL >= 0) then
      begin
        InSelection := False;
        if (i > StartL) and (i < EndL) then InSelection := True
        else if (i = StartL) and (i = EndL) then InSelection := (j >= StartS) and (j <= EndS)
        else if (i = StartL) then InSelection := (j >= StartS)
        else if (i = EndL) then InSelection := (j <= EndS);
        
        if InSelection then
        begin
          Canvas.Brush.Color := clHighlight;
          Canvas.FillRect(Rect(Span.Rect.Left, Span.Rect.Top - OffY, Span.Rect.Right, Span.Rect.Top + Line.Height + Round(Line.Height * 0.3) - OffY));
        end;
      end;
    end;

    // Pass 2: Draw Text and Images
    for j := 0 to High(Line.Spans) do
    begin
      Span := Line.Spans[j];
      if (Span.Rect.Bottom - OffY < 0) or (Span.Rect.Top - OffY > ClientHeight) then
        Continue;

      // Reset to default font properties
      Canvas.Font.Name := Self.Font.Name;
      Canvas.Font.Size := Self.Font.Size;
      Canvas.Font.Style := Self.Font.Style;
      Canvas.Font.Color := Self.Font.Color;
      Canvas.Brush.Style := bsClear;

      case Span.BaseStyle of
        msHeader1: begin Canvas.Font.Size := GetScaledFontSize(18); Canvas.Font.Style := Canvas.Font.Style + [fsBold]; end;
        msHeader2: begin Canvas.Font.Size := GetScaledFontSize(14); Canvas.Font.Style := Canvas.Font.Style + [fsBold]; end;
        msHeader3: begin Canvas.Font.Size := GetScaledFontSize(12); Canvas.Font.Style := Canvas.Font.Style + [fsBold]; end;
        msBold: Canvas.Font.Style := Canvas.Font.Style + [fsBold];
        msItalic: Canvas.Font.Style := Canvas.Font.Style + [fsItalic];
        msUnderline: Canvas.Font.Style := Canvas.Font.Style + [fsUnderline];
        msStrike: Canvas.Font.Style := Canvas.Font.Style + [fsStrikeOut];
        msSub, msSup: begin Canvas.Font.Size := GetScaledFontSize(Max(6, Self.Font.Size - 4)); end;
        msQuote: begin Canvas.Font.Style := Canvas.Font.Style + [fsItalic]; Canvas.Font.Color := $00606060; end;
        msLink: begin Canvas.Font.Style := Canvas.Font.Style + [fsUnderline]; Canvas.Font.Color := clBlue; end;
      end;

      case Span.Style of
        msHeader1: begin Canvas.Font.Size := GetScaledFontSize(18); Canvas.Font.Style := Canvas.Font.Style + [fsBold]; end;
        msHeader2: begin Canvas.Font.Size := GetScaledFontSize(14); Canvas.Font.Style := Canvas.Font.Style + [fsBold]; end;
        msHeader3: begin Canvas.Font.Size := GetScaledFontSize(12); Canvas.Font.Style := Canvas.Font.Style + [fsBold]; end;
        msBold: Canvas.Font.Style := Canvas.Font.Style + [fsBold];
        msItalic: Canvas.Font.Style := Canvas.Font.Style + [fsItalic];
        msUnderline: Canvas.Font.Style := Canvas.Font.Style + [fsUnderline];
        msStrike: Canvas.Font.Style := Canvas.Font.Style + [fsStrikeOut];
        msSub, msSup: begin Canvas.Font.Size := GetScaledFontSize(Max(6, Self.Font.Size - 4)); end;
        msCode, msCodeBlock: begin Canvas.Font.Name := 'Courier New'; Canvas.Font.Color := clBlack; end;
        msHR: begin
          Canvas.Pen.Color := clSilver;
          Canvas.MoveTo(10, Span.Rect.Top - OffY + (Span.Rect.Bottom - Span.Rect.Top) div 2);
          Canvas.LineTo(ClientWidth - FVScrollBar.Width - 10, Span.Rect.Top - OffY + (Span.Rect.Bottom - Span.Rect.Top) div 2);
        end;
        msLink: begin Canvas.Font.Style := Canvas.Font.Style + [fsUnderline]; Canvas.Font.Color := clBlue; end;
      end;

      if Span.Style = msCode then Canvas.Font.Color := clRed;

      if Span.FontColor <> clNone then
        Canvas.Font.Color := Span.FontColor;

      // Selection Highlight Text Color
      if (StartL >= 0) then
      begin
        InSelection := False;
        if (i > StartL) and (i < EndL) then InSelection := True
        else if (i = StartL) and (i = EndL) then InSelection := (j >= StartS) and (j <= EndS)
        else if (i = StartL) then InSelection := (j >= StartS)
        else if (i = EndL) then InSelection := (j <= EndS);
        
        if InSelection then
          Canvas.Font.Color := clHighlightText;
      end;

      if Span.Style = msImage then
      begin
        Canvas.Pen.Color := clSilver;
        Canvas.Pen.Style := psSolid;
        Canvas.Brush.Style := bsClear;
        Canvas.Rectangle(Span.Rect.Left, Span.Rect.Top - OffY, Span.Rect.Right, Span.Rect.Bottom - OffY);
        p := FImageCache.IndexOf(Span.ImageUrl);
        if p >= 0 then
        begin
          ImgItem := TMdImageItem(FImageCache.Objects[p]);
          if not ImgItem.Loading and (ImgItem.Picture.Width > 0) then
            Canvas.StretchDraw(Rect(Span.Rect.Left, Span.Rect.Top - OffY, Span.Rect.Right, Span.Rect.Bottom - OffY), ImgItem.Picture.Graphic)
          else
            Canvas.TextOut(Span.Rect.Left + 5, Span.Rect.Top - OffY + 5, '加载中...');
        end;
      end
      else if Span.Style <> msHR then
      begin
        Canvas.Brush.Style := bsClear;
        
        // Draw bullet for first span of a list line
        if (j = 0) and ((Span.Style = msList) or (Span.BaseStyle = msList)) then
        begin
          Canvas.Brush.Style := bsSolid;
          Canvas.Brush.Color := Canvas.Font.Color;
          Canvas.Ellipse(Span.Rect.Left - 15, Line.Top + Line.MaxAscent - (Line.MaxAscent div 2) - 3 - OffY, 
                         Span.Rect.Left - 9, Line.Top + Line.MaxAscent - (Line.MaxAscent div 2) + 3 - OffY);
          Canvas.Brush.Style := bsClear;
        end;

        Canvas.GetTextMetrics(TM);
        BaselineY := Line.Top + Line.MaxAscent - OffY;
        CharAscent := TM.Height - TM.Descender;

        if Span.Style = msSub then
          Canvas.TextOut(Span.Rect.Left, BaselineY - CharAscent + (CharAscent div 2), Span.Text)
        else if Span.Style = msSup then
          Canvas.TextOut(Span.Rect.Left, BaselineY - CharAscent - (CharAscent div 2), Span.Text)
        else if Span.Style = msCodeBlock then
          Canvas.TextOut(Span.Rect.Left + 10, BaselineY - CharAscent, Span.Text)
        else
          Canvas.TextOut(Span.Rect.Left, BaselineY - CharAscent, Span.Text);
      end;
    end;
  end;
end;

procedure TMdView.Resize;
begin
  inherited Resize;
  UpdateLayout;
end;

procedure TMdView.ScrollBarScroll(Sender: TObject; ScrollCode: TScrollCode; var ScrollPos: Integer);
begin
  Invalidate;
end;

function TMdView.DoMouseWheel(Shift: TShiftState; WheelDelta: Integer; MousePos: TPoint): Boolean;
begin
  FVScrollBar.Position := FVScrollBar.Position - WheelDelta div 2;
  Result := True;
  Invalidate;
end;

end.
